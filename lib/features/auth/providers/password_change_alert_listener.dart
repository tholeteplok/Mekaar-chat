import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/icons.dart';
import '../../../core/navigation/app_navigator.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../data/models/sos_session_model.dart';
import '../../../data/services/notification_service.dart';
import '../../sos/providers/sos_provider.dart';
import 'auth_provider.dart';

enum SecurityAlertKind { passwordChanged, e2eeIdentityReset }

/// Listener Realtime untuk mendeteksi perubahan Kata Sandi (Password),
/// reset identitas E2EE dari sesi lain (`E2EE_IDENTITY_RESET:`), dan
/// penegakan pembekuan akun (AP-04) dari perangkat/sesi lain.
///
/// Channel `postgres_changes` dikelola bersama oleh `AppRealtimeListener`
/// (satu channel global terpadu, bukan per-listener).
class PasswordChangeAlertListener {
  static final Set<String> _localSecurityEventMarkers = <String>{};

  static const String _kLastSeenSecurityEventPrefix =
      'last_seen_security_event_';
  static const String _kLocalSecurityEventsPrefix =
      'local_security_event_markers_';

  /// Mendaftarkan penanda peristiwa keamanan yang dipicu oleh sesi lokal ini
  /// agar tidak memicu peringatan diri sendiri saat Realtime memantul kembali.
  static void registerLocalSecurityEvent(String marker) {
    if (marker.isEmpty) return;
    if (_localSecurityEventMarkers.length >= 64) {
      _localSecurityEventMarkers.remove(_localSecurityEventMarkers.first);
    }
    _localSecurityEventMarkers.add(marker);
  }

  /// Mencatat penanda peristiwa keamanan yang berasal dari sesi perangkat ini
  /// secara persisten per [userId] agar pemeriksaan startup pasca-restart tidak
  /// memperingatkan pembuat aksi sendiri (B-3).
  static Future<void> recordLocalSecurityEventPersisted(
    String userId,
    String marker,
  ) async {
    if (marker.isEmpty) return;
    registerLocalSecurityEvent(marker);
    if (userId.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final existing =
          prefs.getStringList('$_kLocalSecurityEventsPrefix$userId') ??
              <String>[];
      final updated = <String>[
        ...existing.where((e) => e != marker),
        marker,
      ];
      if (updated.length > 32) {
        updated.removeRange(0, updated.length - 32);
      }
      await prefs.setStringList('$_kLocalSecurityEventsPrefix$userId', updated);
      await prefs.setString('$_kLastSeenSecurityEventPrefix$userId', marker);
    } catch (_) {}
  }

  Future<void> _persistLastSeenSecurityEvent(
    String? userId,
    String marker,
  ) async {
    if (userId == null || userId.isEmpty || marker.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('$_kLastSeenSecurityEventPrefix$userId', marker);
    } catch (_) {}
  }

  /// Pemeriksaan startup offline-safe (B-3 & T-4): mendelegasikan klasifikasi
  /// & penguncian `_inFlightSecurityEventMarkers` secara sinkron sebelum `await`
  /// pertama sehingga event realtime yang tiba bersamaan tidak pernah race.
  Future<void> checkPersistedSecurityEventOnStartup({
    required String userId,
    required String? remoteEvent,
  }) async {
    if (_disposed ||
        userId.isEmpty ||
        remoteEvent == null ||
        remoteEvent.isEmpty) {
      return;
    }

    final handledSet = <String>{
      ..._handledSecurityEventMarkers,
      ..._inFlightSecurityEventMarkers,
      ?_lastHandledSecurityEventMarker,
    };

    final kind = classifySecurityEvent(
      hasOldEventField: false,
      oldEvent: null,
      newEvent: remoteEvent,
      handledMarkers: handledSet,
    );

    if (kind != null) {
      await _dispatchSecurityAlertOnce(
        kind: kind,
        userId: userId,
        marker: remoteEvent,
      );
    }
  }

  Future<void> _dispatchSecurityAlertOnce({
    required SecurityAlertKind kind,
    required String? userId,
    required String marker,
  }) async {
    if (_disposed ||
        marker.isEmpty ||
        _localSecurityEventMarkers.contains(marker) ||
        _inFlightSecurityEventMarkers.contains(marker) ||
        _handledSecurityEventMarkers.contains(marker) ||
        _lastHandledSecurityEventMarker == marker) {
      return;
    }

    // Kunci in-flight SECARA SINKRON sebelum `await` apa pun untuk menutup race
    // startup <-> realtime saat membaca SharedPreferences / menampilkan alert.
    _inFlightSecurityEventMarkers.add(marker);
    try {
      if (userId != null && userId.isNotEmpty) {
        List<String> localMarkers = const <String>[];
        String? lastSeen;
        try {
          final prefs = await SharedPreferences.getInstance();
          localMarkers =
              prefs.getStringList('$_kLocalSecurityEventsPrefix$userId') ??
                  const <String>[];
          lastSeen = prefs.getString('$_kLastSeenSecurityEventPrefix$userId');
        } catch (_) {}
        if (_disposed) return;

        if (_localSecurityEventMarkers.contains(marker) ||
            localMarkers.contains(marker)) {
          _lastHandledSecurityEventMarker = marker;
          _handledSecurityEventMarkers.add(marker);
          await _persistLastSeenSecurityEvent(userId, marker);
          return;
        }

        if (lastSeen == marker) {
          _lastHandledSecurityEventMarker = marker;
          _handledSecurityEventMarkers.add(marker);
          return;
        }
      }

      // T-4 (c): Tampilkan alert TERLEBIH DAHULU; hanya persist last-seen & tandai handled
      // setelah penyajian alert berhasil agar kegagalan pra-tampil tidak menghilangkan alert permanen.
      if (kind == SecurityAlertKind.passwordChanged) {
        if (_triggerSecurityAlertOverride != null) {
          await _triggerSecurityAlertOverride();
        } else {
          await _triggerSecurityAlert();
        }
      } else if (kind == SecurityAlertKind.e2eeIdentityReset) {
        if (_triggerE2eeResetAlertOverride != null) {
          await _triggerE2eeResetAlertOverride(marker);
        } else {
          await _triggerE2eeResetAlert();
        }
      }

      _lastHandledSecurityEventMarker = marker;
      _handledSecurityEventMarkers.add(marker);
      await _persistLastSeenSecurityEvent(userId, marker);
    } finally {
      _inFlightSecurityEventMarkers.remove(marker);
    }
  }

  @visibleForTesting
  static void clearLocalSecurityEventsForTest() {
    _localSecurityEventMarkers.clear();
  }

  final Ref? _ref;
  final Logger _log = Logger();
  final Future<SOSSession?> Function()? _getActiveSosOverride;
  final Future<bool> Function()? _getDuressStatusOverride;
  final Future<void> Function()? _localSignOutOverride;
  final void Function(String? reason, String? suspendedAt)?
      _navigateSuspendedOverride;
  final Future<void> Function()? _triggerSecurityAlertOverride;
  final Future<void> Function(String marker)? _triggerE2eeResetAlertOverride;
  final Duration _sosRetryDelay;
  final Duration _sosRecheckInterval;

  bool _disposed = false;
  bool _suspensionLockInProgress = false;
  bool _suspensionEnforced = false;
  String? _lastHandledSecurityEventMarker;
  final Set<String> _handledSecurityEventMarkers = <String>{};
  final Set<String> _inFlightSecurityEventMarkers = <String>{};
  Timer? _sosRecheckTimer;
  String? _pendingSuspensionReason;
  String? _pendingSuspensionAt;

  PasswordChangeAlertListener(
    Ref ref, {
    Future<SOSSession?> Function()? getActiveSosOverride,
    Future<bool> Function()? getDuressStatusOverride,
    Future<void> Function()? localSignOutOverride,
    void Function(String? reason, String? suspendedAt)?
        navigateSuspendedOverride,
    Future<void> Function()? triggerSecurityAlertOverride,
    Future<void> Function(String marker)? triggerE2eeResetAlertOverride,
    Duration sosRetryDelay = const Duration(milliseconds: 400),
    Duration sosRecheckInterval = const Duration(seconds: 15),
  })  : _ref = ref,
        _getActiveSosOverride = getActiveSosOverride,
        _getDuressStatusOverride = getDuressStatusOverride,
        _localSignOutOverride = localSignOutOverride,
        _navigateSuspendedOverride = navigateSuspendedOverride,
        _triggerSecurityAlertOverride = triggerSecurityAlertOverride,
        _triggerE2eeResetAlertOverride = triggerE2eeResetAlertOverride,
        _sosRetryDelay = sosRetryDelay,
        _sosRecheckInterval = sosRecheckInterval;

  @visibleForTesting
  PasswordChangeAlertListener.forTest({
    Future<SOSSession?> Function()? getActiveSosOverride,
    Future<bool> Function()? getDuressStatusOverride,
    Future<void> Function()? localSignOutOverride,
    void Function(String? reason, String? suspendedAt)?
        navigateSuspendedOverride,
    Future<void> Function()? triggerSecurityAlertOverride,
    Future<void> Function(String marker)? triggerE2eeResetAlertOverride,
    Duration sosRetryDelay = Duration.zero,
    Duration sosRecheckInterval = const Duration(milliseconds: 50),
  })  : _ref = null,
        _getActiveSosOverride = getActiveSosOverride,
        _getDuressStatusOverride = getDuressStatusOverride,
        _localSignOutOverride = localSignOutOverride,
        _navigateSuspendedOverride = navigateSuspendedOverride,
        _triggerSecurityAlertOverride = triggerSecurityAlertOverride,
        _triggerE2eeResetAlertOverride = triggerE2eeResetAlertOverride,
        _sosRetryDelay = sosRetryDelay,
        _sosRecheckInterval = sosRecheckInterval;

  /// Mengklasifikasikan payload perubahan `profiles.last_security_event` yang
  /// valid dan belum pernah ditangani atau berasal dari sesi lokal (PM-08, T-E1-5).
  static SecurityAlertKind? classifySecurityEvent({
    required bool hasOldEventField,
    required String? oldEvent,
    required String? newEvent,
    required Set<String> handledMarkers,
  }) {
    if (newEvent == null || newEvent.isEmpty) return null;
    if (_localSecurityEventMarkers.contains(newEvent)) return null;
    if (hasOldEventField && oldEvent == newEvent) return null;
    if (handledMarkers.contains(newEvent)) return null;

    if (newEvent == 'PASSWORD_CHANGED' ||
        newEvent == 'PASSWORD_UPDATE' ||
        newEvent.startsWith('PASSWORD_CHANGED:')) {
      return SecurityAlertKind.passwordChanged;
    }
    if (newEvent == 'E2EE_IDENTITY_RESET' ||
        newEvent.startsWith('E2EE_IDENTITY_RESET:')) {
      return SecurityAlertKind.e2eeIdentityReset;
    }
    return null;
  }

  /// Menentukan apakah payload perubahan `profiles.last_security_event`
  /// harus memicu alert perubahan sandi tepat satu kali per peristiwa (PM-08).
  static bool shouldTriggerPasswordChangeAlert({
    required bool hasOldEventField,
    required String? oldEvent,
    required String? newEvent,
    required String? lastHandledMarker,
  }) {
    final handled = lastHandledMarker != null ? {lastHandledMarker} : <String>{};
    return classifySecurityEvent(
          hasOldEventField: hasOldEventField,
          oldEvent: oldEvent,
          newEvent: newEvent,
          handledMarkers: handled,
        ) ==
        SecurityAlertKind.passwordChanged;
  }

  /// Berlangganan perubahan Auth State lokal (bukan Realtime DB).
  /// Dipanggil oleh `AppRealtimeListener.start()`.
  void startAuthListener() {
    final ref = _ref;
    if (ref == null) return;
    final supabaseService = ref.read(supabaseServiceProvider);
    final userId = supabaseService.currentUserId;
    if (userId == null) {
      _log.w('PasswordChangeAlertListener: user belum login, skip.');
      return;
    }

    supabaseService.client.auth.onAuthStateChange.listen((data) {
      if (_disposed) return;
      if (data.event == AuthChangeEvent.userUpdated) {
        _log.i(
          'PasswordChangeAlertListener: Auth event USER_UPDATED terdeteksi.',
        );
      }
    });
  }

  /// Dipanggil oleh `AppRealtimeListener` saat ada UPDATE di tabel profiles
  /// milik user yang sedang login.
  Future<void> handleProfileUpdated(PostgresChangePayload payload) {
    return processProfileUpdate(
      oldRecord: payload.oldRecord,
      newRecord: payload.newRecord,
    );
  }

  Future<void> processProfileUpdate({
    required Map<String, dynamic> oldRecord,
    required Map<String, dynamic> newRecord,
  }) async {
    if (_disposed) return;

    // AP-04 / T-P2-8: Penegakan suspensi real-time fail-closed & cek ulang SOS
    final newRow = newRecord;
    final isSuspended = newRow['is_suspended'] as bool? ?? false;
    if (isSuspended) {
      await _handleSuspensionDetected(
        reason: newRow['suspension_reason'] as String?,
        suspendedAt: newRow['suspended_at'] as String?,
      );
      return;
    }

    final hasOldEventField = oldRecord.containsKey('last_security_event');
    final oldEvent = oldRecord['last_security_event'] as String?;
    final newEvent = newRecord['last_security_event'] as String?;

    final handledSet = <String>{
      ..._handledSecurityEventMarkers,
      ..._inFlightSecurityEventMarkers,
      ?_lastHandledSecurityEventMarker,
    };

    final kind = classifySecurityEvent(
      hasOldEventField: hasOldEventField,
      oldEvent: oldEvent,
      newEvent: newEvent,
      handledMarkers: handledSet,
    );

    final targetUserId =
        (newRecord['id'] as String?) ?? _ref?.read(supabaseServiceProvider).currentUserId;

    if (kind != null && newEvent != null) {
      await _dispatchSecurityAlertOnce(
        kind: kind,
        userId: targetUserId,
        marker: newEvent,
      );
    }
  }

  Future<SOSSession?> _fetchActiveSosWithRetry() async {
    const maxAttempts = 3;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        if (_getActiveSosOverride != null) {
          return await _getActiveSosOverride();
        }
        return await _ref!.read(sosRepositoryProvider).getActiveSOS();
      } catch (e) {
        _log.w('SOS check gagal pada percobaan ${attempt + 1}/$maxAttempts: $e');
        if (attempt < maxAttempts - 1 && _sosRetryDelay > Duration.zero) {
          await Future.delayed(_sosRetryDelay);
        }
      }
    }
    // Fail-closed: jika pemeriksaan SOS gagal terus setelah retry,
    // jangan biarkan sesi tersuspensi lolos tanpa penegakan.
    return null;
  }

  Future<void> _handleSuspensionDetected({
    required String? reason,
    required String? suspendedAt,
  }) async {
    if (_disposed || _suspensionEnforced || _suspensionLockInProgress) return;
    _suspensionLockInProgress = true;
    try {
      final activeSos = await _fetchActiveSosWithRetry();
      if (_disposed || _suspensionEnforced) return;

      if (activeSos != null) {
        _pendingSuspensionReason = reason;
        _pendingSuspensionAt = suspendedAt;
        _scheduleSosRecheck();
        return;
      }

      await _enforceSuspensionLockout(reason: reason, suspendedAt: suspendedAt);
    } finally {
      _suspensionLockInProgress = false;
    }
  }

  void _scheduleSosRecheck() {
    if (_disposed || _suspensionEnforced || _sosRecheckTimer != null) return;
    _sosRecheckTimer = Timer.periodic(_sosRecheckInterval, (timer) async {
      if (_disposed || _suspensionEnforced) {
        timer.cancel();
        _sosRecheckTimer = null;
        return;
      }
      if (_suspensionLockInProgress) return;
      _suspensionLockInProgress = true;
      try {
        final activeSos = await _fetchActiveSosWithRetry();
        if (_disposed || _suspensionEnforced) return;
        if (activeSos == null) {
          await _enforceSuspensionLockout(
            reason: _pendingSuspensionReason,
            suspendedAt: _pendingSuspensionAt,
          );
        }
      } finally {
        _suspensionLockInProgress = false;
      }
    });
  }

  Future<void> _enforceSuspensionLockout({
    required String? reason,
    required String? suspendedAt,
  }) async {
    if (_disposed || _suspensionEnforced) return;
    _suspensionEnforced = true;
    _sosRecheckTimer?.cancel();
    _sosRecheckTimer = null;

    final currentUser = _ref?.read(supabaseServiceProvider).currentUser;
    final currentProfileHasPin = _ref?.read(authProvider).profile?.hasPin;
    final suspendedUserId = currentUser?.id;
    final suspendedEmail = currentUser?.email;
    final isGoogleOnly =
        _ref?.read(authRepositoryProvider).isGoogleOnlyAccount(currentUser) ??
            false;

    bool? resolvedServerHasPin = currentProfileHasPin;
    bool serverHasPinIsFresh = false;
    try {
      final authRepo = _ref?.read(authRepositoryProvider);
      if (authRepo != null && currentUser != null) {
        final freshProfile = await authRepo
            .getProfile(allowCacheFallback: false)
            .timeout(const Duration(milliseconds: 1200), onTimeout: () => null);
        if (freshProfile != null && freshProfile.id == currentUser.id) {
          resolvedServerHasPin = freshProfile.hasPin;
          serverHasPinIsFresh = true;
        }
      }
    } catch (_) {
      serverHasPinIsFresh = false;
    }

    try {
      if (_localSignOutOverride != null) {
        await _localSignOutOverride();
      } else if (_ref != null) {
        await _ref
            .read(supabaseServiceProvider)
            .client
            .auth
            .signOut(scope: SignOutScope.local);
      }
    } catch (e) {
      _log.w('Gagal signOut lokal saat suspensi ditegakkan: $e');
    }

    if (_disposed) return;

    if (_navigateSuspendedOverride != null) {
      _navigateSuspendedOverride(reason, suspendedAt);
      return;
    }

    AppNavigator.navigatorKey.currentState?.pushNamedAndRemoveUntil(
      AppRoutes.accountSuspended,
      (route) => false,
      arguments: {
        'reason': reason,
        'suspendedAt': suspendedAt,
        'userId': suspendedUserId,
        'email': suspendedEmail,
        'isGoogleOnly': isGoogleOnly,
        'serverHasPin': resolvedServerHasPin,
        'serverHasPinIsFresh': serverHasPinIsFresh,
      },
    );
  }

  Future<void> _triggerSecurityAlert() async {
    _log.w('🚨 PASSWORD CHANGE DETECTED FROM OTHER DEVICE!');

    await NotificationService.showNormalNotification(
      title: '🚨 PERINGATAN KEAMANAN AKUN',
      body:
          'Kata sandi Anda baru saja diubah di perangkat lain. Ketuk untuk mengamankan akun.',
    );

    final context = AppNavigator.currentContext;
    if (context == null || !context.mounted) return;

    MekaarDialog.showConfirmation(
      context: context,
      title: '🚨 Password Diubah di Sesi Lain',
      message:
          'Sistem mendeteksi bahwa kata sandi akun Mekaar Anda baru saja diubah melalui perangkat/sesi lain.\n\nDemi keamanan data & pesan E2EE Anda, harap verifikasi identitas atau keluar dari sesi ini.',
      icon: const Icon(
        SolarIconsOutline.shieldWarning,
        color: MekaarColors.sosRed,
        size: 28,
      ),
      barrierDismissible: false,
      isDestructive: true,
      actions: [
        TextButton(
          onPressed: () async {
            Navigator.of(context).pop();
            await _ref?.read(authProvider.notifier).logout();
          },
          child: const Text(
            'Keluar Sekarang',
            style: TextStyle(color: MekaarColors.sosRed),
          ),
        ),
        ElevatedButton(
          onPressed: () {
            Navigator.of(context).pop();
            Navigator.pushNamed(
              context,
              AppRoutes.pin,
              arguments: false,
            );
          },
          style: ElevatedButton.styleFrom(
            backgroundColor: MekaarColors.accentOf(context),
          ),
          child: const Text('Verifikasi PIN'),
        ),
      ],
    );
  }

  Future<void> _triggerE2eeResetAlert() async {
    _log.w('⚠️ E2EE IDENTITY RESET DETECTED FROM OTHER SESSION!');
    const message =
        'Kunci enkripsi akun Anda telah direset dari sesi lain. '
        'Riwayat terenkripsi lama mungkin tidak dapat dibaca lagi. '
        'Jika ini bukan Anda, segera amankan akun Anda.';

    await NotificationService.showNormalNotification(
      title: 'Peringatan Kunci Enkripsi Direset',
      body: message,
    );

    final context = AppNavigator.currentContext;
    if (context == null || !context.mounted) return;

    MekaarDialog.showConfirmation(
      context: context,
      title: 'Kunci Enkripsi Direset',
      message: message,
      icon: Icon(
        MekaarIcons.warning,
        color: MekaarColors.errorTextOf(context),
        size: 28,
      ),
      barrierDismissible: false,
      isDestructive: true,
      actions: [
        TextButton(
          onPressed: () async {
            Navigator.of(context).pop();
            await _ref?.read(authProvider.notifier).logout();
          },
          child: Text(
            'Keluar Sekarang',
            style: TextStyle(color: MekaarColors.errorTextOf(context)),
          ),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Mengerti'),
        ),
      ],
    );
  }

  void dispose() {
    _disposed = true;
    _sosRecheckTimer?.cancel();
    _sosRecheckTimer = null;
  }
}

final passwordChangeAlertListenerProvider =
    Provider<PasswordChangeAlertListener>((ref) {
  final listener = PasswordChangeAlertListener(ref);
  ref.onDispose(listener.dispose);
  return listener;
});
