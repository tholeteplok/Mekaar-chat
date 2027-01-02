import 'dart:async';
import 'package:flutter/foundation.dart';

/// Koordinator jendela *grace* siklus hidup aplikasi (D-C4).
///
/// Saat aplikasi membuka *system picker* (galeri, kamera, perekam, pemotong foto,
/// atau pemilih berkas), OS Android/iOS sering memicu `AppLifecycleState.paused`
/// sebentar. Koordinator ini menunda teardown engine v2 / zeroize / lock selama
/// jendela *grace* singkat agar pekerjaan sah pengguna tidak terputus, dan tetap
/// menjadwalkan *timer* penutup sehingga teardown pasti dieksekusi begitu *grace*
/// habis (termasuk saat *await* picker belum selesai) atau saat `forceImmediate`.
class AppLifecycleGraceCoordinator {
  AppLifecycleGraceCoordinator._();

  static final AppLifecycleGraceCoordinator instance =
      AppLifecycleGraceCoordinator._();

  static const Duration defaultPickerGrace = Duration(seconds: 90);

  @visibleForTesting
  DateTime Function()? clockOverride;

  int _activeExternalFlows = 0;
  DateTime? _graceUntilUtc;
  Future<void>? _pendingTeardown;
  bool _teardownCancelled = false;
  bool _graceExpired = false;
  Timer? _graceExpiryTimer;
  ({
    Future<void> Function() closeV2Session,
    Future<void> Function() zeroizeAllKeys,
    Future<void> Function() lockVault,
  })? _deferredTeardownCallbacks;

  DateTime _nowUtc() => (clockOverride ?? DateTime.now)().toUtc();

  @visibleForTesting
  bool get hasScheduledGraceTimer => _graceExpiryTimer?.isActive ?? false;

  Future<void>? get activeTeardownFuture => _pendingTeardown;

  bool get isInGracePeriod {
    final until = _graceUntilUtc;
    if (until != null && !_nowUtc().isBefore(until)) {
      return false;
    }
    if (_activeExternalFlows > 0) return true;
    if (until == null) return false;
    return _nowUtc().isBefore(until);
  }

  void _cancelGraceTimer() {
    _graceExpiryTimer?.cancel();
    _graceExpiryTimer = null;
  }

  void _scheduleGraceTimerIfNeeded() {
    final until = _graceUntilUtc;
    if (until == null || _deferredTeardownCallbacks == null) {
      _cancelGraceTimer();
      return;
    }
    final remaining = until.difference(_nowUtc());
    _cancelGraceTimer();
    if (remaining <= Duration.zero) {
      _fireGraceExpiredTeardown();
      return;
    }
    _graceExpiryTimer = Timer(remaining, _fireGraceExpiredTeardown);
  }

  void _fireGraceExpiredTeardown() {
    _cancelGraceTimer();
    final callbacks = _deferredTeardownCallbacks;
    if (callbacks == null || _teardownCancelled) return;
    _deferredTeardownCallbacks = null;
    _graceUntilUtc = null;
    _graceExpired = true;
    unawaited(
      runSerializedTeardown(
        closeV2Session: callbacks.closeV2Session,
        zeroizeAllKeys: callbacks.zeroizeAllKeys,
        lockVault: callbacks.lockVault,
        forceImmediate: true,
      ),
    );
  }

  /// Membungkus operasi picker eksternal (galeri/kamera/file/cropper).
  Future<T> runWithExternalFlow<T>(
    Future<T> Function() action, {
    Duration postReturnGrace = const Duration(seconds: 2),
    Duration? graceDurationOverride,
  }) async {
    _activeExternalFlows++;
    _teardownCancelled = true;
    _graceExpired = false;
    final candidate =
        _nowUtc().add(graceDurationOverride ?? defaultPickerGrace);
    if (_graceUntilUtc == null || candidate.isAfter(_graceUntilUtc!)) {
      _graceUntilUtc = candidate;
    }
    try {
      return await action();
    } finally {
      _activeExternalFlows = (_activeExternalFlows - 1).clamp(0, 1 << 20);
      if (_activeExternalFlows == 0) {
        if (_deferredTeardownCallbacks != null && !_teardownCancelled) {
          _graceUntilUtc = _nowUtc().add(postReturnGrace);
          _scheduleGraceTimerIfNeeded();
        } else if (!_graceExpired) {
          _graceUntilUtc = _nowUtc().add(postReturnGrace);
        }
      }
    }
  }

  /// Menandai awal *grace* eksplisit (untuk API callback non-Future).
  void beginGrace([Duration duration = defaultPickerGrace]) {
    _teardownCancelled = true;
    _graceExpired = false;
    _graceUntilUtc = _nowUtc().add(duration);
    _cancelGraceTimer();
  }

  /// Membatalkan *grace* tertunda saat aplikasi kembali ke foreground (`resumed`).
  void onAppResumed() {
    _teardownCancelled = true;
    _graceExpired = false;
    _deferredTeardownCallbacks = null;
    _cancelGraceTimer();
    if (_activeExternalFlows == 0) {
      _graceUntilUtc = null;
    }
  }

  /// Menjalankan teardown secara terurut ketika `paused` / `detached`.
  /// Pada `forceImmediate == true` (mis. `detached` atau logout), mengabaikan *grace*.
  Future<void> runSerializedTeardown({
    required Future<void> Function() closeV2Session,
    required Future<void> Function() zeroizeAllKeys,
    required Future<void> Function() lockVault,
    bool forceImmediate = false,
  }) async {
    if (!forceImmediate && isInGracePeriod) {
      _teardownCancelled = false;
      _deferredTeardownCallbacks = (
        closeV2Session: closeV2Session,
        zeroizeAllKeys: zeroizeAllKeys,
        lockVault: lockVault,
      );
      _scheduleGraceTimerIfNeeded();
      return;
    }
    _cancelGraceTimer();
    _deferredTeardownCallbacks = null;
    _teardownCancelled = false;
    final existing = _pendingTeardown;
    if (existing != null) {
      return existing;
    }
    late final Future<void> job;
    job = () async {
      Object? closeError;
      StackTrace? closeStack;
      try {
        if (_teardownCancelled && !forceImmediate) return;
        // Urutan wajib D-C4: tutup handle Rust -> zeroize semua slot RAM -> kunci brankas.
        // Penutupan belum terkonfirmasi tidak membatalkan zeroize/
        // lockVault dan tidak ditelan: error diteruskan sesudahnya.
        try {
          await closeV2Session();
        } catch (e, st) {
          closeError = e;
          closeStack = st;
        }
        if (_teardownCancelled && !forceImmediate) return;
        await zeroizeAllKeys();
        if (_teardownCancelled && !forceImmediate) return;
        await lockVault();
        if (closeError != null) {
          Error.throwWithStackTrace(closeError, closeStack!);
        }
      } finally {
        if (identical(_pendingTeardown, job)) {
          _pendingTeardown = null;
        }
      }
    }();
    _pendingTeardown = job;
    return job;
  }

  void resetForTesting() {
    _cancelGraceTimer();
    _activeExternalFlows = 0;
    _graceUntilUtc = null;
    _pendingTeardown = null;
    _deferredTeardownCallbacks = null;
    _teardownCancelled = false;
    _graceExpired = false;
    clockOverride = null;
  }
}
