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
  static int _screenGeneration = 0;
  static int _proximityGeneration = 0;

  /// Status apakah wakelock sedang aktif.
  static bool get isEnabled => _isEnabled;

  /// Status apakah proximity screen-off wakelock sedang aktif.
  static bool get isProximityEnabled => _isProximityEnabled;

  @visibleForTesting
  static String? get activeOwnerToken => _activeOwnerToken;

  @visibleForTesting
  static String? get activeProximityOwnerToken => _activeProximityOwnerToken;

  static bool _canAcquireForOwner(String? ownerToken) {
    if (ownerToken == null || ownerToken.isEmpty) {
      return _activeOwnerToken == null && _activeProximityOwnerToken == null;
    }
    final screenOk = _activeOwnerToken == null || _activeOwnerToken == ownerToken;
    final proxOk = _activeProximityOwnerToken == null ||
        _activeProximityOwnerToken == ownerToken;
    return screenOk && proxOk;
  }

  static bool _canReleaseScreenForOwner(String? ownerToken) {
    if (ownerToken == null || ownerToken.isEmpty) {
      return _activeOwnerToken == null;
    }
    return _activeOwnerToken == null || _activeOwnerToken == ownerToken;
  }

  static bool _canReleaseProximityForOwner(String? ownerToken) {
    if (ownerToken == null || ownerToken.isEmpty) {
      return _activeProximityOwnerToken == null;
    }
    return _activeProximityOwnerToken == null ||
        _activeProximityOwnerToken == ownerToken;
  }

  /// Memindahkan kepemilikan wakelock (dan proximity bila aktif) secara atomik
  /// dari [fromToken] ke [toToken] (mis. transisi IncomingCallScreen -> CallScreen).
  /// Jika tidak ada pemilik aktif saat ini, langsung menetapkan [toToken].
  static bool transferOwnership({
    required String? fromToken,
    required String toToken,
  }) {
    final cleanTo = toToken.trim();
    if (cleanTo.isEmpty) return false;
    final cleanFrom = fromToken?.trim();
    final canTransferScreen = _activeOwnerToken == null ||
        _activeOwnerToken == cleanTo ||
        (cleanFrom != null &&
            cleanFrom.isNotEmpty &&
            _activeOwnerToken == cleanFrom);
    final canTransferProximity = _activeProximityOwnerToken == null ||
        _activeProximityOwnerToken == cleanTo ||
        (cleanFrom != null &&
            cleanFrom.isNotEmpty &&
            _activeProximityOwnerToken == cleanFrom);
    if (!canTransferScreen || !canTransferProximity) return false;
    if (_activeOwnerToken != null) {
      _activeOwnerToken = cleanTo;
    }
    if (_activeProximityOwnerToken != null) {
      _activeProximityOwnerToken = cleanTo;
    }
    return true;
  }

  /// Mengaktifkan wakelock agar layar tetap menyala dan tidak terkena timeout kunci layar.
  /// Tidak mencuri token dari pemilik aktif lain.
  /// Token hanya dikomit setelah channel native mengonfirmasi sukses; gagal/error
  /// me-rollback token yang diklaim panggilan ini.
  static Future<bool> enable({String? ownerToken}) async {
    if (!_canAcquireForOwner(ownerToken)) return false;
    final cleanOwner =
        (ownerToken != null && ownerToken.isNotEmpty) ? ownerToken : null;
    final hadOwnerBefore = _activeOwnerToken != null;
    final previousOwner = _activeOwnerToken;
    final gen = ++_screenGeneration;
    if (cleanOwner != null) {
      _activeOwnerToken = cleanOwner;
    }
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      if (gen != _screenGeneration) return false;
      _isEnabled = true;
      return true;
    }
    try {
      final success = await _channel.invokeMethod<bool>('enable');
      if (gen != _screenGeneration) return false;
      if (success == true) {
        _isEnabled = true;
        _logger.d('WakelockService: Layar dikunci tetap menyala (FLAG_KEEP_SCREEN_ON aktif)');
        return true;
      }
      if (!hadOwnerBefore &&
          _activeOwnerToken == cleanOwner &&
          !_isEnabled &&
          !_isProximityEnabled) {
        _activeOwnerToken = previousOwner;
      }
      return false;
    } catch (e) {
      if (gen == _screenGeneration &&
          !hadOwnerBefore &&
          _activeOwnerToken == cleanOwner &&
          !_isEnabled &&
          !_isProximityEnabled) {
        _activeOwnerToken = previousOwner;
      }
      _logger.w('WakelockService: Gagal mengaktifkan wakelock: $e');
      return false;
    }
  }

  /// Menonaktifkan wakelock hanya bila [ownerToken] cocok dengan pemilik aktif
  /// (mencegah cleanup sesi basi mematikan wakelock sesi panggilan baru).
  static Future<bool> disable({String? ownerToken}) async {
    if (!_canReleaseScreenForOwner(ownerToken)) return false;
    final cleanOwner =
        (ownerToken != null && ownerToken.isNotEmpty) ? ownerToken : null;
    final gen = ++_screenGeneration;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      if (gen != _screenGeneration) return false;
      _isEnabled = false;
      if (cleanOwner != null &&
          cleanOwner == _activeOwnerToken &&
          !_isProximityEnabled) {
        _activeOwnerToken = null;
      }
      return true;
    }
    try {
      final success = await _channel.invokeMethod<bool>('disable');
      if (gen != _screenGeneration) return false;
      if (success == true) {
        _isEnabled = false;
        if (cleanOwner != null &&
            cleanOwner == _activeOwnerToken &&
            !_isProximityEnabled) {
          _activeOwnerToken = null;
        }
        _logger.d('WakelockService: Layar kembali normal (FLAG_KEEP_SCREEN_ON dilepas)');
        return true;
      }
      return false;
    } catch (e) {
      _logger.w('WakelockService: Gagal menonaktifkan wakelock: $e');
      return false;
    }
  }

  /// Mengaktifkan proximity screen-off wake lock Android (mematikan layar + sentuh saat dekat telinga).
  /// Token proximity hanya dikomit setelah channel native mengembalikan `true`.
  static Future<bool> enableProximityScreenOff({String? ownerToken}) async {
    if (!_canAcquireForOwner(ownerToken)) return false;
    final cleanOwner =
        (ownerToken != null && ownerToken.isNotEmpty) ? ownerToken : null;
    final hadScreenOwner = _activeOwnerToken != null;
    final hadProxOwner = _activeProximityOwnerToken != null;
    final prevScreenOwner = _activeOwnerToken;
    final prevProxOwner = _activeProximityOwnerToken;
    final gen = ++_proximityGeneration;
    if (cleanOwner != null) {
      _activeOwnerToken = cleanOwner;
      _activeProximityOwnerToken = cleanOwner;
    }
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      if (gen == _proximityGeneration && !hadProxOwner) {
        _activeProximityOwnerToken = prevProxOwner;
      }
      if (gen == _proximityGeneration && !hadScreenOwner && !_isEnabled) {
        _activeOwnerToken = prevScreenOwner;
      }
      return false;
    }
    try {
      final success = await _channel.invokeMethod<bool>('enableProximity');
      if (gen != _proximityGeneration) return false;
      final ok = success == true;
      _isProximityEnabled = ok;
      if (ok) {
        _logger.d('WakelockService: Proximity screen-off diaktifkan (earpiece)');
      } else {
        if (!hadProxOwner && _activeProximityOwnerToken == cleanOwner) {
          _activeProximityOwnerToken = prevProxOwner;
        }
        if (!hadScreenOwner &&
            _activeOwnerToken == cleanOwner &&
            !_isEnabled) {
          _activeOwnerToken = prevScreenOwner;
        }
      }
      return ok;
    } catch (e) {
      if (gen == _proximityGeneration) {
        if (!hadProxOwner && _activeProximityOwnerToken == cleanOwner) {
          _activeProximityOwnerToken = prevProxOwner;
        }
        if (!hadScreenOwner &&
            _activeOwnerToken == cleanOwner &&
            !_isEnabled) {
          _activeOwnerToken = prevScreenOwner;
        }
      }
      _logger.w('WakelockService: Gagal mengaktifkan proximity wakelock: $e');
      return false;
    }
  }

  /// Melepas proximity screen-off wake lock hanya bila [ownerToken] cocok dengan pemilik aktif.
  /// Jika [waitForNoProximity] true, layar baru menyala setelah ponsel dijauhkan dari telinga.
  static Future<bool> disableProximityScreenOff({
    bool waitForNoProximity = false,
    String? ownerToken,
  }) async {
    if (!_canReleaseProximityForOwner(ownerToken)) return false;
    final cleanOwner =
        (ownerToken != null && ownerToken.isNotEmpty) ? ownerToken : null;
    final gen = ++_proximityGeneration;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      if (gen != _proximityGeneration) return false;
      _isProximityEnabled = false;
      if (cleanOwner != null && cleanOwner == _activeProximityOwnerToken) {
        _activeProximityOwnerToken = null;
      }
      if (cleanOwner != null && cleanOwner == _activeOwnerToken && !_isEnabled) {
        _activeOwnerToken = null;
      }
      return true;
    }
    try {
      final success = await _channel.invokeMethod<bool>(
        'disableProximity',
        {'waitForNoProximity': waitForNoProximity},
      );
      if (gen != _proximityGeneration) return false;
      if (success == true) {
        _isProximityEnabled = false;
        if (cleanOwner != null && cleanOwner == _activeProximityOwnerToken) {
          _activeProximityOwnerToken = null;
        }
        if (cleanOwner != null &&
            cleanOwner == _activeOwnerToken &&
            !_isEnabled) {
          _activeOwnerToken = null;
        }
        _logger.d('WakelockService: Proximity screen-off dilepas');
        return true;
      }
      return false;
    } catch (e) {
      _logger.w('WakelockService: Gagal melepas proximity wakelock: $e');
      return false;
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _isEnabled = false;
    _isProximityEnabled = false;
    _activeOwnerToken = null;
    _activeProximityOwnerToken = null;
    _screenGeneration = 0;
    _proximityGeneration = 0;
  }
}
