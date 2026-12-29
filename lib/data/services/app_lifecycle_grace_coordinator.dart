import 'dart:async';

/// Koordinator jendela *grace* siklus hidup aplikasi (D-C4).
///
/// Saat aplikasi membuka *system picker* (galeri, kamera, perekam, pemotong foto,
/// atau pemilih berkas), OS Android/iOS sering memicu `AppLifecycleState.paused`
/// sebentar. Koordinator ini menunda teardown engine v2 / zeroize / lock selama
/// jendela *grace* singkat agar pekerjaan sah pengguna tidak terputus, dan tetap
/// langsung melakukan teardown begitu *grace* habis atau saat tidak ada picker aktif.
class AppLifecycleGraceCoordinator {
  AppLifecycleGraceCoordinator._();

  static final AppLifecycleGraceCoordinator instance =
      AppLifecycleGraceCoordinator._();

  static const Duration defaultPickerGrace = Duration(seconds: 90);

  int _activeExternalFlows = 0;
  DateTime? _graceUntilUtc;
  Future<void>? _pendingTeardown;
  bool _teardownCancelled = false;

  bool get isInGracePeriod {
    if (_activeExternalFlows > 0) return true;
    final until = _graceUntilUtc;
    if (until == null) return false;
    return DateTime.now().toUtc().isBefore(until);
  }

  /// Membungkus operasi picker eksternal (galeri/kamera/file/cropper).
  Future<T> runWithExternalFlow<T>(
    Future<T> Function() action, {
    Duration postReturnGrace = const Duration(seconds: 2),
  }) async {
    _activeExternalFlows++;
    _teardownCancelled = true;
    final candidate = DateTime.now().toUtc().add(defaultPickerGrace);
    if (_graceUntilUtc == null || candidate.isAfter(_graceUntilUtc!)) {
      _graceUntilUtc = candidate;
    }
    try {
      return await action();
    } finally {
      _activeExternalFlows = (_activeExternalFlows - 1).clamp(0, 1 << 20);
      if (_activeExternalFlows == 0) {
        _graceUntilUtc = DateTime.now().toUtc().add(postReturnGrace);
      }
    }
  }

  /// Menandai awal *grace* eksplisit (untuk API callback non-Future).
  void beginGrace([Duration duration = defaultPickerGrace]) {
    _teardownCancelled = true;
    _graceUntilUtc = DateTime.now().toUtc().add(duration);
  }

  /// Membatalkan *grace* tertunda saat aplikasi kembali ke foreground (`resumed`).
  void onAppResumed() {
    _teardownCancelled = true;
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
      return;
    }
    _teardownCancelled = false;
    final existing = _pendingTeardown;
    if (existing != null) {
      return existing;
    }
    late final Future<void> job;
    job = () async {
      try {
        if (_teardownCancelled && !forceImmediate) return;
        // Urutan wajib D-C4: tutup handle Rust -> zeroize semua slot RAM -> kunci brankas.
        await closeV2Session();
        await zeroizeAllKeys();
        await lockVault();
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
    _activeExternalFlows = 0;
    _graceUntilUtc = null;
    _pendingTeardown = null;
    _teardownCancelled = false;
  }
}
