import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logger/logger.dart';

/// Service untuk mengontrol native Wakelock (FLAG_KEEP_SCREEN_ON).
/// Mencegah layar mati / timeout kunci layar saat panggilan suara atau video
/// sedang aktif.
class WakelockService {
  static final Logger _logger = Logger();
  static const MethodChannel _channel =
      MethodChannel('com.mekaar.mekaar_chat/wakelock');

  static bool _isEnabled = false;
  static bool _isProximityEnabled = false;
  static String? _activeOwnerToken;
  static String? _activeProximityOwnerToken;

  /// Status apakah wakelock sedang aktif.
  static bool get isEnabled => _isEnabled;

  /// Status apakah proximity screen-off wakelock sedang aktif.
  static bool get isProximityEnabled => _isProximityEnabled;

  @visibleForTesting
  static String? get activeOwnerToken => _activeOwnerToken;

  static bool _canAcquireForOwner(String? ownerToken) {
    if (ownerToken == null || ownerToken.isEmpty) {
      return _activeOwnerToken == null;
    }
    return _activeOwnerToken == null || _activeOwnerToken == ownerToken;
  }

  static bool _canReleaseForOwner(String? ownerToken) {
    if (ownerToken == null || ownerToken.isEmpty) {
      return _activeOwnerToken == null;
    }
    return _activeOwnerToken == null || _activeOwnerToken == ownerToken;
  }

  /// Mengaktifkan wakelock agar layar tetap menyala dan tidak terkena timeout kunci layar.
  /// Tidak mencuri token dari pemilik aktif lain.
  static Future<void> enable({String? ownerToken}) async {
    if (!_canAcquireForOwner(ownerToken)) return;
    if (ownerToken != null && ownerToken.isNotEmpty) {
      _activeOwnerToken = ownerToken;
    }
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      _isEnabled = true;
      return;
    }
    try {
      final success = await _channel.invokeMethod<bool>('enable');
      if (success == true) {
        _isEnabled = true;
        _logger.d('WakelockService: Layar dikunci tetap menyala (FLAG_KEEP_SCREEN_ON aktif)');
      }
    } catch (e) {
      _logger.w('WakelockService: Gagal mengaktifkan wakelock: $e');
    }
  }

  /// Menonaktifkan wakelock hanya bila [ownerToken] cocok dengan pemilik aktif
  /// (mencegah cleanup sesi basi mematikan wakelock sesi panggilan baru).
  static Future<void> disable({String? ownerToken}) async {
    if (!_canReleaseForOwner(ownerToken)) return;
    if (ownerToken != null && ownerToken == _activeOwnerToken) {
      _activeOwnerToken = null;
    }
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      _isEnabled = false;
      return;
    }
    try {
      final success = await _channel.invokeMethod<bool>('disable');
      if (success == true) {
        _isEnabled = false;
        _logger.d('WakelockService: Layar kembali normal (FLAG_KEEP_SCREEN_ON dilepas)');
      }
    } catch (e) {
      _logger.w('WakelockService: Gagal menonaktifkan wakelock: $e');
    }
  }

  /// Mengaktifkan proximity screen-off wake lock Android (mematikan layar + sentuh saat dekat telinga).
  static Future<bool> enableProximityScreenOff({String? ownerToken}) async {
    if (!_canAcquireForOwner(ownerToken)) return false;
    if (ownerToken != null && ownerToken.isNotEmpty) {
      _activeOwnerToken = ownerToken;
      _activeProximityOwnerToken = ownerToken;
    }
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      final success = await _channel.invokeMethod<bool>('enableProximity');
      _isProximityEnabled = success == true;
      if (_isProximityEnabled) {
        _logger.d('WakelockService: Proximity screen-off diaktifkan (earpiece)');
      }
      return _isProximityEnabled;
    } catch (e) {
      _logger.w('WakelockService: Gagal mengaktifkan proximity wakelock: $e');
      return false;
    }
  }

  /// Melepas proximity screen-off wake lock hanya bila [ownerToken] cocok dengan pemilik aktif.
  /// Jika [waitForNoProximity] true, layar baru menyala setelah ponsel dijauhkan dari telinga.
  static Future<void> disableProximityScreenOff({
    bool waitForNoProximity = false,
    String? ownerToken,
  }) async {
    if (!_canReleaseForOwner(ownerToken)) return;
    if (ownerToken != null && ownerToken == _activeProximityOwnerToken) {
      _activeProximityOwnerToken = null;
    }
    if (ownerToken != null && ownerToken == _activeOwnerToken && !_isEnabled) {
      _activeOwnerToken = null;
    }
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      _isProximityEnabled = false;
      return;
    }
    try {
      final success = await _channel.invokeMethod<bool>(
        'disableProximity',
        {'waitForNoProximity': waitForNoProximity},
      );
      if (success == true) {
        _isProximityEnabled = false;
        _logger.d('WakelockService: Proximity screen-off dilepas');
      }
    } catch (e) {
      _logger.w('WakelockService: Gagal melepas proximity wakelock: $e');
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _isEnabled = false;
    _isProximityEnabled = false;
    _activeOwnerToken = null;
    _activeProximityOwnerToken = null;
  }
}
