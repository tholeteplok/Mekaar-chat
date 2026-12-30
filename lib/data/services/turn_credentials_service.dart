import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';

import '../../core/constants/webrtc_config.dart';
import 'supabase_service.dart';

typedef TurnCredentialsFetcher = Future<dynamic> Function();

/// Mengambil kredensial TURN Cloudflare berumur pendek dari Edge Function
/// `turn-credentials`, dengan cache di memori dan auto-eviction saat kedaluwarsa.
///
/// - Cache dianggap basi 1 jam sebelum `expiresAt`, jadi panggilan berulang
///   memakai cache yang sama tanpa membebani Edge Function.
/// - Pada kegagalan apa pun (belum login, EF belum di-deploy, timeout, jaringan
///   putus) mengembalikan `null` — TIDAK melempar — agar alur panggilan
///   jatuh ke fallback statis Metered / openrelay di [WebRtcConfig].
class TurnCredentialsService {
  TurnCredentialsService._();

  static const String _functionName = 'turn-credentials';

  /// Cache dianggap basi 1 jam sebelum kedaluwarsa.
  static const int staleMarginSeconds = 3600;
  static const int _defaultTtlSeconds = 14400;
  static const Duration _backendTimeout = Duration(seconds: 10);

  static Map<String, dynamic>? _cachedEntry;
  static int _cachedExpiresAtEpoch = 0;
  static Future<Map<String, dynamic>?>? _inFlightFetch;

  @visibleForTesting
  static TurnCredentialsFetcher? fetcherOverride;

  @visibleForTesting
  static int Function()? clockOverride;

  static int _nowEpoch() =>
      clockOverride?.call() ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000);

  /// Entri TURN Cloudflare yang masih segar dari cache, atau `null`.
  static Map<String, dynamic>? get cachedEntry =>
      _isCacheFresh ? _cachedEntry : null;

  /// Epoch kedaluwarsa (detik) dari entri cache saat ini, atau `null`.
  static int? get cachedExpiresAtEpoch =>
      _isCacheFresh ? _cachedExpiresAtEpoch : null;

  /// `true` bila [expiresAtEpoch] kosong atau sudah memasuki jendela basi 1 jam.
  static bool isEpochStale(int? expiresAtEpoch) {
    if (expiresAtEpoch == null || expiresAtEpoch <= 0) return true;
    return _nowEpoch() >= expiresAtEpoch - staleMarginSeconds;
  }

  static bool get hasInFlightFetch => _inFlightFetch != null;

  /// Memanaskan kredensial TURN di latar belakang secara idempoten (fire-and-forget).
  /// Tidak pernah melempar exception dan menumpang `_inFlightFetch` jika sudah berjalan.
  static void prewarm() {
    if (_isCacheFresh || _inFlightFetch != null) return;
    unawaited(fetchIceServerEntry().then<void>((_) {}, onError: (_) {}));
  }

  static bool get _isCacheFresh {
    if (_cachedEntry == null) return false;
    return _nowEpoch() < _cachedExpiresAtEpoch - staleMarginSeconds;
  }

  /// Mengambil satu entri `iceServers` Cloudflare
  /// (`{'urls': [...], 'username': ..., 'credential': ...}`).
  ///
  /// Mengembalikan `null` bila tidak ada kredensial segar yang bisa dipakai
  /// atau melebihi [timeout]. Pemanggil memakai hasil ini sebagai `dynamicTurn`
  /// pada `WebRtcConfig.buildIceConfiguration`.
  static Future<Map<String, dynamic>?> fetchIceServerEntry({
    bool forceRefresh = false,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (!forceRefresh && _isCacheFresh) return _cachedEntry;

    if (forceRefresh || _inFlightFetch == null) {
      late final Future<Map<String, dynamic>?> future;
      future = _fetchFromBackend().whenComplete(() {
        if (identical(_inFlightFetch, future)) {
          _inFlightFetch = null;
        }
      });
      _inFlightFetch = future;
    }

    try {
      return await _inFlightFetch!.timeout(timeout);
    } catch (e) {
      debugPrint(
        'TurnCredentialsService: timeout/gagal menunggu kredensial TURN ($e)',
      );
      return null;
    }
  }

  static Future<Map<String, dynamic>?> _fetchFromBackend() async {
    try {
      final rawData = await (fetcherOverride != null
          ? fetcherOverride!()
          : _invokeEdgeFunction());

      final parsed = _normalizePayload(rawData);
      if (parsed == null) return null;

      _cachedEntry = parsed.entry;
      _cachedExpiresAtEpoch = parsed.expiresAtEpoch;
      WebRtcConfig.setDynamicTurnEntry(
        parsed.entry,
        expiresAtEpoch: parsed.expiresAtEpoch,
      );
      return parsed.entry;
    } catch (e) {
      // Diam seperti pola fallback push: tidak memblokir alur panggilan.
      debugPrint(
        'TurnCredentialsService: gagal mengambil kredensial TURN ($e)',
      );
      return null;
    }
  }

  static Future<dynamic> _invokeEdgeFunction() async {
    if (!SupabaseService.isInitialized) return null;
    final client = SupabaseService().client;
    if (client.auth.currentUser == null) return null;

    final response = await client.functions
        .invoke(_functionName, body: <String, dynamic>{})
        .timeout(_backendTimeout);

    if (response.status != 200 || response.data == null) return null;
    return response.data;
  }

  static ({Map<String, dynamic> entry, int expiresAtEpoch})? _normalizePayload(
    dynamic rawData,
  ) {
    if (rawData == null) return null;

    dynamic decoded = rawData;
    if (decoded is String) {
      try {
        decoded = jsonDecode(decoded);
      } catch (_) {
        return null;
      }
    }

    if (decoded is! Map) return null;
    final data = Map<String, dynamic>.from(decoded);

    final rawIceServers = data['iceServers'];
    if (rawIceServers is! Map) return null;
    final iceServers = Map<String, dynamic>.from(rawIceServers);

    final rawUrls = iceServers['urls'];
    final username = iceServers['username'];
    final credential = iceServers['credential'];

    final List<String> urls;
    if (rawUrls is List) {
      urls = rawUrls
          .map((e) => e?.toString().trim() ?? '')
          .where((u) => u.isNotEmpty)
          .toList();
    } else if (rawUrls is String && rawUrls.trim().isNotEmpty) {
      urls = [rawUrls.trim()];
    } else {
      return null;
    }

    if (urls.isEmpty) return null;
    if (username is! String || username.isEmpty) return null;
    if (credential is! String || credential.isEmpty) return null;

    final nowEpoch = _nowEpoch();
    final rawExpiresAt = data['expiresAt'];
    final expiresAtEpoch = rawExpiresAt is num
        ? rawExpiresAt.toInt()
        : nowEpoch + _defaultTtlSeconds;

    if (expiresAtEpoch <= nowEpoch) return null;

    final prioritizedUrls = WebRtcConfig.prioritizeUdpTurnUrls(urls);

    return (
      entry: <String, dynamic>{
        'urls': prioritizedUrls,
        'username': username,
        'credential': credential,
      },
      expiresAtEpoch: expiresAtEpoch,
    );
  }

  /// Menghapus cache kredensial TURN (dipanggil saat logout dan dalam pengujian).
  static void clearCache() {
    _cachedEntry = null;
    _cachedExpiresAtEpoch = 0;
    _inFlightFetch = null;
    WebRtcConfig.clearDynamicTurnEntry();
  }

  @visibleForTesting
  static void resetForTest() {
    fetcherOverride = null;
    clockOverride = null;
    clearCache();
  }
}
