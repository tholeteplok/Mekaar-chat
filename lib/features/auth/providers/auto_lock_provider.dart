import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/navigation/app_navigator.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/opt_in_diagnostics_service.dart';
import '../../../data/repositories/chat_repository.dart';
import '../../../data/services/local_message_database.dart';
import '../../../data/services/video_playback_lifecycle_service.dart';
import '../../../data/services/notification_service.dart';
import '../../../data/services/protocol_v2_service.dart';
import '../../../data/services/push_notification_service.dart';
import '../../chat/providers/private_vault_provider.dart';
import 'auth_provider.dart';

/// Opsi batas waktu kunci otomatis aplikasi (Auto-Lock Timeout).
/// Wajib aktif dengan batas maksimal 30 menit (1800 detik); opsi Nonaktif dihapus.
enum AutoLockTimeout {
  system(
    keyName: 'system',
    label: 'Saat Layar Terkunci',
    description:
        'Aplikasi terkunci seketika saat layar ponsel mati atau terkunci.',
    duration: Duration.zero,
  ),
  thirtySeconds(
    keyName: '30s',
    label: '30 Detik',
    description:
        'Terkunci setelah 30 detik tidak aktif atau berada di latar belakang.',
    duration: Duration(seconds: 30),
  ),
  oneMinute(
    keyName: '1m',
    label: '1 Menit',
    description:
        'Terkunci setelah 1 menit tidak aktif atau berada di latar belakang.',
    duration: Duration(minutes: 1),
  ),
  thirtyMinutes(
    keyName: '30m',
    label: '30 Menit',
    description:
        'Terkunci setelah 30 menit tidak aktif atau berada di latar belakang.',
    duration: Duration(minutes: 30),
  ),
  custom(
    keyName: 'custom',
    label: 'Kustom',
    description:
        'Atur sendiri batas waktu kunci otomatis aplikasi (maks. 30 menit).',
    duration: Duration(minutes: 5),
  );

  final String keyName;
  final String label;
  final String description;
  final Duration? duration;

  const AutoLockTimeout({
    required this.keyName,
    required this.label,
    required this.description,
    required this.duration,
  });

  static AutoLockTimeout fromKey(String? key) {
    if (key == null) return AutoLockTimeout.oneMinute;
    if (key == '5m' || key == 'off') return AutoLockTimeout.custom;
    return AutoLockTimeout.values.firstWhere(
      (e) => e.keyName == key,
      orElse: () => AutoLockTimeout.oneMinute,
    );
  }
}

/// Kontrak satu rangkaian peristiwa lifecycle auto-lock (dipakai bersama
/// oleh implementasi Dart saat ini dan protokol v2 Rust nanti).
enum AutoLockLifecycleEvent {
  foregroundIdleExpired,
  appBackgrounded,
  appResumed,
  callStarted,
  callEnded,
  sosStarted,
  sosEnded,
  processColdStart,
}

/// Notifier untuk mengelola preferensi Auto-Lock Timeout pengguna.
class AutoLockTimeoutNotifier extends StateNotifier<AutoLockTimeout> {
  static const String prefKey = 'mekaar_auto_lock_timeout';
  static const String customDurationSecondsKey =
      'mekaar_auto_lock_custom_seconds';
  static const String clampedNoticePrefKey =
      'mekaar_auto_lock_clamped_notice_v1';
  static const int minCustomSeconds = 5;
  static const int maxCustomSeconds = 1800; // 30 menit
  static const Duration defaultCustomDuration = Duration(minutes: 5);

  final SharedPreferences? _prefs;
  Duration _customDuration = defaultCustomDuration;
  final ValueNotifier<Duration> customDurationListenable =
      ValueNotifier<Duration>(defaultCustomDuration);
  late final Future<void> initialized;

  AutoLockTimeoutNotifier([this._prefs]) : super(AutoLockTimeout.oneMinute) {
    if (_prefs != null) {
      _applyLoadedPrefs(_prefs);
      initialized = Future.value();
    } else {
      initialized = _load();
    }
  }

  void _applyLoadedPrefs(SharedPreferences prefs) {
    final savedKey = prefs.getString(prefKey);
    final savedSeconds = prefs.getInt(customDurationSecondsKey);

    if (savedKey == 'off') {
      // Migrasi dari Nonaktif -> 30 menit (1800 detik) + catat notifikasi.
      const clamped = Duration(seconds: maxCustomSeconds);
      _customDuration = clamped;
      customDurationListenable.value = clamped;
      state = AutoLockTimeout.custom;
      unawaited(prefs.setString(prefKey, AutoLockTimeout.custom.keyName));
      unawaited(prefs.setInt(customDurationSecondsKey, maxCustomSeconds));
      unawaited(prefs.setBool(clampedNoticePrefKey, true));
      return;
    }

    final loaded = AutoLockTimeout.fromKey(savedKey);
    int? sanitizedSeconds;
    bool wasClamped = false;
    if (savedSeconds != null) {
      if (savedSeconds > maxCustomSeconds) {
        sanitizedSeconds = maxCustomSeconds;
        wasClamped = true;
      } else if (savedSeconds < minCustomSeconds) {
        sanitizedSeconds = minCustomSeconds;
      } else {
        sanitizedSeconds = savedSeconds;
      }
    }

    final loadedCustom = sanitizedSeconds != null
        ? Duration(seconds: sanitizedSeconds)
        : defaultCustomDuration;
    _customDuration = loadedCustom;
    customDurationListenable.value = loadedCustom;
    state = loaded;

    if (wasClamped) {
      unawaited(prefs.setInt(customDurationSecondsKey, maxCustomSeconds));
      unawaited(prefs.setBool(clampedNoticePrefKey, true));
    }
  }

  /// Timeout efektif yang ditegakkan (tampilan == penegakan).
  AutoLockTimeout get enforcedTimeout => state;

  /// Durasi kustom yang aktif untuk tampilan UI.
  Duration get customDuration => _customDuration;

  /// Durasi kustom efektif yang ditegakkan (tampilan == penegakan).
  Duration get enforcedCustomDuration => _customDuration;

  /// Durasi efektif yang ditegakkan oleh AutoLockController.
  Duration? get enforcedDuration {
    final t = enforcedTimeout;
    if (t == AutoLockTimeout.custom) return enforcedCustomDuration;
    return t.duration;
  }

  Future<void> reload() => _load();

  Future<void> _load() async {
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    if (!mounted) return;
    _applyLoadedPrefs(prefs);
  }

  Future<bool> consumeClampedNotice() async {
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    final pending = prefs.getBool(clampedNoticePrefKey) ?? false;
    if (pending) {
      await prefs.remove(clampedNoticePrefKey);
    }
    return pending;
  }

  Future<void> setTimeout(AutoLockTimeout timeout) async {
    state = timeout;
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    await prefs.setString(prefKey, timeout.keyName);
  }

  Future<void> setCustomDuration(Duration duration) async {
    final clampedSeconds =
        duration.inSeconds.clamp(minCustomSeconds, maxCustomSeconds);
    final sanitized = Duration(seconds: clampedSeconds);
    _customDuration = sanitized;
    customDurationListenable.value = sanitized;
    state = AutoLockTimeout.custom;
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    await prefs.setString(prefKey, AutoLockTimeout.custom.keyName);
    await prefs.setInt(customDurationSecondsKey, clampedSeconds);
  }

  @override
  void dispose() {
    customDurationListenable.dispose();
    super.dispose();
  }
}

/// Provider preferensi AutoLockTimeout.
final autoLockTimeoutProvider =
    StateNotifierProvider<AutoLockTimeoutNotifier, AutoLockTimeout>((ref) {
  return AutoLockTimeoutNotifier();
});

/// Controller terpusat untuk memantau lifecycle foreground/background dan mengeksekusi Auto-Lock.
class AutoLockController {
  DateTime? _lastPausedAt;
  DateTime? _lastActivityAt;
  Timer? _foregroundIdleTimer;
  bool _isLockScreenActive = false;
  final ValueNotifier<bool> sessionUnlockedNotifier = ValueNotifier<bool>(false);
  bool _isIncomingCallVaultUnlocking = false;
  bool _isInActiveCall = false;
  bool _isSosActive = false;
  bool _deferredLockRequested = false;
  bool _pendingLockAfterCall = false;
  final List<NotificationRoute> _pendingRoutes = <NotificationRoute>[];
  static const int _maxPendingRoutes = 10;

  bool get isLockScreenActive => _isLockScreenActive;
  bool get isSessionUnlocked => sessionUnlockedNotifier.value;
  bool get isIncomingCallVaultUnlocking => _isIncomingCallVaultUnlocking;
  bool get isInActiveCall => _isInActiveCall;
  bool get isSosActive => _isSosActive;
  bool get hasDeferredLockRequest => _deferredLockRequested;
  bool get hasPendingLockAfterCall => _pendingLockAfterCall;
  DateTime? get lastActivityAt => _lastActivityAt;

  void setIncomingCallVaultUnlocking(bool active) {
    _isIncomingCallVaultUnlocking = active;
  }

  bool consumeDeferredLockRequest() {
    final requested = _deferredLockRequested;
    _deferredLockRequested = false;
    return requested;
  }

  /// Mengevaluasi apakah penguncian layar harus ditunda saat ada sesi buka-Vault panggilan masuk
  /// atau panggilan aktif sedang berlangsung.
  bool deferLockIfUnlockingVault() {
    if (_isIncomingCallVaultUnlocking) {
      _deferredLockRequested = true;
      return true;
    }
    if (_isInActiveCall) {
      _pendingLockAfterCall = true;
      return true;
    }
    return false;
  }

  NotificationRoute? get pendingNotificationRoute =>
      _pendingRoutes.isNotEmpty ? _pendingRoutes.last : null;
  List<NotificationRoute> get pendingNotificationRoutes =>
      List.unmodifiable(_pendingRoutes);

  void markPinScreenActive(bool active) {
    _isLockScreenActive = active;
    if (active) {
      sessionUnlockedNotifier.value = false;
      OptInDiagnosticsService.instance.updateSessionGate(
        isAuthenticated: false,
        isPinUnlocked: false,
        isDecoy: false,
        isGuest: false,
      );
      _foregroundIdleTimer?.cancel();
      _foregroundIdleTimer = null;
      unawaited(PushNotificationService.syncAppLocked(true));
    }
  }

  /// Menandai aplikasi resmi terbuka oleh autentikasi valid dan menghapus stempel pause
  /// agar rute notifikasi tertunda tidak mengunci ulang aplikasi saat replay.
  void markAppUnlocked({WidgetRef? ref, ProviderContainer? container}) {
    _isLockScreenActive = false;
    _lastPausedAt = null;
    _pendingLockAfterCall = false;
    sessionUnlockedNotifier.value = true;
    final auth = ref != null
        ? ref.read(authProvider)
        : container?.read(authProvider);
    if (auth != null) {
      OptInDiagnosticsService.instance.updateSessionGate(
        isAuthenticated: auth.user != null,
        isPinUnlocked: true,
        isDecoy: auth.isDecoyActive || LocalMessageDatabase.instance.isDecoy,
        isGuest: auth.isGuestActive,
      );
    }
    unawaited(PushNotificationService.syncAppLocked(false));
    recordUserActivity(ref: ref, container: container);
  }

  void onAppPaused() {
    handleLifecycleEvent(AutoLockLifecycleEvent.appBackgrounded);
  }

  /// Mencatat aktivitas pengguna di latar depan dan menjadwalkan ulang timer idle.
  void recordUserActivity({WidgetRef? ref, ProviderContainer? container}) {
    _lastActivityAt = DateTime.now().toUtc();
    if (_isLockScreenActive || _lastPausedAt != null) {
      _foregroundIdleTimer?.cancel();
      _foregroundIdleTimer = null;
      return;
    }

    AutoLockTimeoutNotifier? notifier;
    if (ref != null) {
      notifier = ref.read(autoLockTimeoutProvider.notifier);
    } else if (container != null) {
      notifier = container.read(autoLockTimeoutProvider.notifier);
    }
    if (notifier == null) return;

    final timeout = notifier.enforcedTimeout;
    final duration = notifier.enforcedDuration;
    _foregroundIdleTimer?.cancel();
    _foregroundIdleTimer = null;

    if (timeout == AutoLockTimeout.system ||
        duration == null ||
        duration <= Duration.zero) {
      return;
    }

    _foregroundIdleTimer = Timer(duration, () {
      unawaited(
        handleLifecycleEvent(
          AutoLockLifecycleEvent.foregroundIdleExpired,
          ref: ref,
          container: container,
        ),
      );
    });
  }

  /// Kontrak tunggal pemrosesan event lifecycle auto-lock.
  Future<void> handleLifecycleEvent(
    AutoLockLifecycleEvent event, {
    WidgetRef? ref,
    ProviderContainer? container,
  }) async {
    switch (event) {
      case AutoLockLifecycleEvent.processColdStart:
        _isLockScreenActive = true;
        sessionUnlockedNotifier.value = false;
        _foregroundIdleTimer?.cancel();
        _foregroundIdleTimer = null;
        unawaited(PushNotificationService.syncAppLocked(true));
        return;

      case AutoLockLifecycleEvent.appBackgrounded:
        _lastPausedAt = DateTime.now().toUtc();
        _foregroundIdleTimer?.cancel();
        _foregroundIdleTimer = null;
        return;

      case AutoLockLifecycleEvent.appResumed:
        final pausedAt = _lastPausedAt;
        _lastPausedAt = null;
        if (pausedAt == null || _isLockScreenActive) {
          recordUserActivity(ref: ref, container: container);
          return;
        }
        final notifier = ref != null
            ? ref.read(autoLockTimeoutProvider.notifier)
            : container?.read(autoLockTimeoutProvider.notifier);
        if (notifier == null) return;
        final timeout = notifier.enforcedTimeout;
        final effectiveDuration = notifier.enforcedDuration;
        final elapsed = DateTime.now().toUtc().difference(pausedAt);

        final shouldLock = timeout == AutoLockTimeout.system ||
            (effectiveDuration != null && elapsed >= effectiveDuration);
        if (shouldLock) {
          _attemptLock(ref: ref, container: container);
        } else {
          recordUserActivity(ref: ref, container: container);
        }
        return;

      case AutoLockLifecycleEvent.foregroundIdleExpired:
        if (_isLockScreenActive || _lastPausedAt != null) return;
        _attemptLock(ref: ref, container: container);
        return;

      case AutoLockLifecycleEvent.callStarted:
        _isInActiveCall = true;
        return;

      case AutoLockLifecycleEvent.callEnded:
        _isInActiveCall = false;
        if (_pendingLockAfterCall) {
          _pendingLockAfterCall = false;
          _attemptLock(ref: ref, container: container);
        } else {
          recordUserActivity(ref: ref, container: container);
        }
        return;

      case AutoLockLifecycleEvent.sosStarted:
        _isSosActive = true;
        return;

      case AutoLockLifecycleEvent.sosEnded:
        _isSosActive = false;
        return;
    }
  }

  void _attemptLock({WidgetRef? ref, ProviderContainer? container}) {
    if (_isLockScreenActive) return;
    if (_isIncomingCallVaultUnlocking) {
      _deferredLockRequested = true;
      return;
    }
    if (_isInActiveCall) {
      _pendingLockAfterCall = true;
      return;
    }
    // Jangan menahan layar SOS yang sedang aktif.
    if (_isSosActive) {
      return;
    }

    final authState = ref != null
        ? ref.read(authProvider)
        : container?.read(authProvider);
    if (authState == null || authState.user == null || !authState.isPinSet) {
      return;
    }

    if (ref != null) {
      lockApplication(ref);
    } else if (container != null) {
      lockApplicationWithContainer(container);
    }
  }

  String _routeTargetKey(NotificationRoute route) {
    final target = switch (route.type) {
      NotificationRouteType.message => route.roomId ?? '',
      NotificationRouteType.call => route.callId ?? route.roomId ?? '',
      NotificationRouteType.sos => route.sessionId ?? '',
      NotificationRouteType.chatRequests => 'chat_requests',
    };
    return '${route.type.name}:$target';
  }

  void enqueuePendingRoute(NotificationRoute route) {
    final key = _routeTargetKey(route);
    _pendingRoutes.removeWhere((existing) => _routeTargetKey(existing) == key);
    if (_pendingRoutes.length >= _maxPendingRoutes) {
      _pendingRoutes.removeAt(0);
    }
    _pendingRoutes.add(route);
  }

  void setPendingRoute(NotificationRoute route) => enqueuePendingRoute(route);

  bool get hasPendingRoutes => _pendingRoutes.isNotEmpty;

  List<NotificationRoute> peekPendingRoutes() =>
      List<NotificationRoute>.unmodifiable(_pendingRoutes);

  NotificationRoute? consumePendingRoute() {
    final routes = consumePendingRoutes();
    return routes.isNotEmpty ? routes.last : null;
  }

  List<NotificationRoute> consumePendingRoutes() {
    if (_pendingRoutes.isEmpty) return const <NotificationRoute>[];
    final snapshot = List<NotificationRoute>.from(_pendingRoutes);
    _pendingRoutes.clear();
    return snapshot;
  }

  /// Menghapus rute notifikasi tertunda hanya untuk room di dalam [roomIds].
  void removePendingRoutesForRooms(Set<String> roomIds) {
    if (roomIds.isEmpty || _pendingRoutes.isEmpty) return;
    _pendingRoutes.removeWhere((r) => r.roomId != null && roomIds.contains(r.roomId));
  }

  /// Mengevaluasi apakah aplikasi sedang dalam status terkunci.
  bool isAppLockedWithContainer(ProviderContainer container) {
    if (_isLockScreenActive) return true;

    final routeName = AppNavigator.currentRouteName;
    if (routeName == AppRoutes.pin || routeName == AppRoutes.splash) {
      return true;
    }

    final authState = container.read(authProvider);
    if (!authState.isPinSet) return false;

    final pausedAt = _lastPausedAt;
    if (pausedAt != null) {
      final notifier = container.read(autoLockTimeoutProvider.notifier);
      final timeout = notifier.enforcedTimeout;
      final effectiveDuration = notifier.enforcedDuration;
      if (timeout == AutoLockTimeout.system) {
        return true;
      } else if (effectiveDuration != null) {
        final elapsed = DateTime.now().toUtc().difference(pausedAt);
        if (elapsed >= effectiveDuration) {
          return true;
        }
      }
    }

    return false;
  }

  bool isAppLocked(WidgetRef ref) {
    if (_isLockScreenActive) return true;

    final routeName = AppNavigator.currentRouteName;
    if (routeName == AppRoutes.pin || routeName == AppRoutes.splash) {
      return true;
    }

    final authState = ref.read(authProvider);
    if (!authState.isPinSet) return false;

    final pausedAt = _lastPausedAt;
    if (pausedAt != null) {
      final notifier = ref.read(autoLockTimeoutProvider.notifier);
      final timeout = notifier.enforcedTimeout;
      final effectiveDuration = notifier.enforcedDuration;
      if (timeout == AutoLockTimeout.system) {
        return true;
      } else if (effectiveDuration != null) {
        final elapsed = DateTime.now().toUtc().difference(pausedAt);
        if (elapsed >= effectiveDuration) {
          return true;
        }
      }
    }

    return false;
  }

  /// Mengevaluasi apakah aplikasi perlu dikunci saat kembali aktif (resumed).
  Future<void> handleAppResumed(WidgetRef ref) => handleLifecycleEvent(
        AutoLockLifecycleEvent.appResumed,
        ref: ref,
      );

  /// Mengunci aplikasi secara instan menggunakan ProviderContainer
  void lockApplicationWithContainer(ProviderContainer container) {
    if (_isLockScreenActive) return;
    if (deferLockIfUnlockingVault()) return;

    _foregroundIdleTimer?.cancel();
    _foregroundIdleTimer = null;
    container.read(unlockedVaultSlotsProvider.notifier).state = {};
    container.read(privateVaultUnlockedProvider.notifier).state = false;
    ChatRepository.clearAllSessionCaches();
    VideoPlaybackLifecycleService.instance.notifyInterruption(
      VideoInterruptionReason.appLocked,
    );
    unawaited(VideoPlaybackLifecycleService.instance.sweepAllVideoCaches());
    unawaited(NotificationService.cancelNonSosNotifications());
    unawaited(PushNotificationService.syncAppLocked(true));
    unawaited(
      ProtocolV2Service.instance
          .teardownAtomically(reason: ProtocolV2TeardownReason.autoLock)
          .catchError((Object e) {
            debugPrint(
              '[AutoLock] Teardown v2 belum terkonfirmasi, handle '
              'terkarantina+retry latar: $e',
            );
          }),
    );

    // Keputusan 2A: flush agregat chat sebelum menutup sessionGate.
    unawaited(OptInDiagnosticsService.instance.flushChatDiagnostics());
    sessionUnlockedNotifier.value = false;
    final auth = container.read(authProvider);
    OptInDiagnosticsService.instance.updateSessionGate(
      isAuthenticated: auth.user != null,
      isPinUnlocked: false,
      isDecoy: auth.isDecoyActive || LocalMessageDatabase.instance.isDecoy,
      isGuest: auth.isGuestActive,
    );

    final nav = AppNavigator.navigatorKey.currentState;
    if (nav != null) {
      _isLockScreenActive = true;
      nav.pushNamedAndRemoveUntil(
        AppRoutes.pin,
        (route) => false,
        arguments: false, // isSetup: false
      );
    }
  }

  /// Mengunci aplikasi secara instan dan mengarahkan ke PinScreen
  void lockApplication(WidgetRef ref) {
    if (_isLockScreenActive) return;
    if (deferLockIfUnlockingVault()) return;

    _foregroundIdleTimer?.cancel();
    _foregroundIdleTimer = null;
    ref.read(unlockedVaultSlotsProvider.notifier).state = {};
    ref.read(privateVaultUnlockedProvider.notifier).state = false;
    ChatRepository.clearAllSessionCaches();
    VideoPlaybackLifecycleService.instance.notifyInterruption(
      VideoInterruptionReason.appLocked,
    );
    unawaited(VideoPlaybackLifecycleService.instance.sweepAllVideoCaches());
    unawaited(NotificationService.cancelNonSosNotifications());
    unawaited(PushNotificationService.syncAppLocked(true));
    unawaited(
      ProtocolV2Service.instance
          .teardownAtomically(reason: ProtocolV2TeardownReason.autoLock)
          .catchError((Object e) {
            debugPrint(
              '[AutoLock] Teardown v2 belum terkonfirmasi, handle '
              'terkarantina+retry latar: $e',
            );
          }),
    );

    // Keputusan 2A: flush agregat chat sebelum menutup sessionGate.
    unawaited(OptInDiagnosticsService.instance.flushChatDiagnostics());
    sessionUnlockedNotifier.value = false;
    final auth = ref.read(authProvider);
    OptInDiagnosticsService.instance.updateSessionGate(
      isAuthenticated: auth.user != null,
      isPinUnlocked: false,
      isDecoy: auth.isDecoyActive || LocalMessageDatabase.instance.isDecoy,
      isGuest: auth.isGuestActive,
    );

    final nav = AppNavigator.navigatorKey.currentState;
    if (nav != null) {
      _isLockScreenActive = true;
      nav.pushNamedAndRemoveUntil(
        AppRoutes.pin,
        (route) => false,
        arguments: false, // isSetup: false
      );
    }
  }
}

final autoLockControllerProvider = Provider<AutoLockController>((ref) {
  return AutoLockController();
});
