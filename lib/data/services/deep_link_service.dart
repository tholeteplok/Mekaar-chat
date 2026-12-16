import 'dart:async';
import 'package:app_links/app_links.dart';
import 'package:logger/logger.dart';
import 'supabase_service.dart';

enum RecoveryGateDecision {
  navigateNow,
  queuePending,
  rejectSilent,
}

/// Menangkap deep link mekaarchat://reset-password yang dikirim Supabase
/// lewat email reset password, lalu menukarnya jadi sesi pemulihan lewat
/// Supabase SDK. Navigasi ke layar set-password-baru TIDAK dilakukan di
/// sini -- itu didengarkan lewat Supabase.instance.client.auth.
/// onAuthStateChange (event passwordRecovery) di main.dart dengan gerbang mode.
class DeepLinkService {
  static final Logger _logger = Logger();
  static final AppLinks _appLinks = AppLinks();
  static StreamSubscription<Uri>? _subscription;

  static String? _lastHandledUri;
  static DateTime? _lastHandledAt;
  static bool _pendingPasswordRecovery = false;
  static DateTime? _pendingRecoveryQueuedAtUtc;

  static bool get hasPendingPasswordRecovery => _pendingPasswordRecovery;

  /// Tandai adanya event pemulihan kata sandi sebelum Navigator/PIN siap.
  static void markPendingPasswordRecovery({DateTime? nowUtc}) {
    _pendingPasswordRecovery = true;
    _pendingRecoveryQueuedAtUtc = (nowUtc ?? DateTime.now()).toUtc();
  }

  /// Mengintip apakah ada pemulihan kata sandi tertunda yang masih valid
  /// tanpa mengonsumsinya; bila sudah melewati [maxAge], buang diam-diam.
  static bool peekPendingPasswordRecovery({
    DateTime? nowUtc,
    Duration maxAge = const Duration(hours: 1),
  }) {
    if (!_pendingPasswordRecovery) return false;
    final queuedAt = _pendingRecoveryQueuedAtUtc;
    if (queuedAt != null) {
      final now = (nowUtc ?? DateTime.now()).toUtc();
      if (now.difference(queuedAt) > maxAge) {
        _pendingPasswordRecovery = false;
        _pendingRecoveryQueuedAtUtc = null;
        return false;
      }
    }
    return true;
  }

  /// Konsumsi flag pemulihan kata sandi tertunda sekali saja.
  /// Bila sudah melewati [maxAge] sebelum PIN dimasukkan, buang diam-diam.
  static bool consumePendingPasswordRecovery({
    DateTime? nowUtc,
    Duration maxAge = const Duration(hours: 1),
  }) {
    if (!_pendingPasswordRecovery) return false;
    final queuedAt = _pendingRecoveryQueuedAtUtc;
    _pendingPasswordRecovery = false;
    _pendingRecoveryQueuedAtUtc = null;
    if (queuedAt != null) {
      final now = (nowUtc ?? DateTime.now()).toUtc();
      if (now.difference(queuedAt) > maxAge) {
        return false;
      }
    }
    return true;
  }

  /// Gerbang mode pemulihan kata sandi (Fase 4 — identik di kedua sesi):
  /// - Tautan reset kata sandi TIDAK dibuang diam-diam di sesi Guest/Decoy.
  /// - Mode duress / sudah di layar sandi baru: tolak diam.
  /// - Aplikasi terkunci / panggilan aktif / navigator belum siap: antrekan (queuePending)
  ///   dan baru dibuka sesudah PIN, sesi mana pun yang dibuka.
  static RecoveryGateDecision evaluateRecoveryNavigation({
    required bool isDuress,
    bool isGuestOrDecoy = false,
    required bool isVaultLocked,
    required bool isCallActive,
    required bool isNavigatorReady,
    required bool alreadyOnNewPassword,
  }) {
    if (isDuress || alreadyOnNewPassword) {
      return RecoveryGateDecision.rejectSilent;
    }
    if (!isNavigatorReady || isVaultLocked || isCallActive) {
      return RecoveryGateDecision.queuePending;
    }
    return RecoveryGateDecision.navigateNow;
  }

  static bool isDuplicateUriForTest(String uriStr, DateTime now) {
    if (_lastHandledUri == uriStr &&
        _lastHandledAt != null &&
        now.difference(_lastHandledAt!) < const Duration(seconds: 3)) {
      return true;
    }
    _lastHandledUri = uriStr;
    _lastHandledAt = now;
    return false;
  }

  static Future<void> initialize() async {
    try {
      // Tangani cold-start: app dibuka PERTAMA KALI lewat link ini.
      final initialUri = await _appLinks.getInitialLink();
      if (initialUri != null) {
        await _handleUri(initialUri);
      }
    } catch (e) {
      _logger.w('DeepLinkService: gagal ambil initial link: $e');
    }

    // Tangani link yang datang SAAT app sudah berjalan (warm/background).
    _subscription = _appLinks.uriLinkStream.listen(
      _handleUri,
      onError: (e) => _logger.w('DeepLinkService: stream error: $e'),
    );
  }

  static Future<void> _handleUri(Uri uri) async {
    // PM-10: Jangan pernah log query/fragment URI pemulihan karena mengandung token/kode OTP.
    _logger.i('DeepLinkService: menerima URI scheme=${uri.scheme} host=${uri.host}');
    if (uri.scheme != 'mekaarchat' || uri.host != 'reset-password') {
      return; // bukan link yang kita tangani, abaikan
    }

    // Deduplikasi menggunakan URI persis agar tautan kedua berbeda dalam <3 detik tetap diproses.
    final rawKey = uri.toString();
    if (isDuplicateUriForTest(rawKey, DateTime.now().toUtc())) {
      return;
    }

    try {
      // Menukar kode/token di URL jadi sesi Supabase aktif.
      await SupabaseService().client.auth.getSessionFromUrl(uri);
    } catch (e) {
      _logger.w('DeepLinkService: gagal tukar sesi dari URL pemulihan');
    }
  }

  static void dispose() {
    _subscription?.cancel();
    _subscription = null;
  }
}
