import 'package:flutter/foundation.dart';

/// Keputusan kebijakan mode Anti-IP Leak (`relayOnly`) sebelum membangun `RTCPeerConnection`.
enum RelayCallDecision {
  /// Pengguna tidak meminta mode relay-only; panggilan langsung diizinkan.
  directAllowed,

  /// Pengguna meminta mode relay-only dan TURN privat valid tersedia.
  relayEnforced,

  /// Pengguna meminta mode relay-only tetapi tidak ada TURN privat yang valid.
  /// Panggilan WAJIB dibatalkan (fail-closed) tanpa turun ke `iceTransportPolicy: 'all'`.
  abortNoPrivateTurn,
}

/// Dilempar saat `buildIceConfiguration(relayOnly: true)` dipanggil tanpa TURN privat valid.
class RelayTurnUnavailableException implements Exception {
  final String message;
  const RelayTurnUnavailableException([
    this.message = 'Panggilan dibatalkan: server relay tidak tersedia.',
  ]);

  @override
  String toString() => 'RelayTurnUnavailableException: $message';
}

/// WebRtcConfig — Sumber tunggal konfigurasi ICE & TURN untuk WebRTC.
/// Digunakan oleh seluruh layanan WebRTC di aplikasi (Panggilan 1:1 dan Emergency).
class WebRtcConfig {
  WebRtcConfig._();

  static const String _turnUrl = String.fromEnvironment('TURN_URL');
  static const String _turnUsername = String.fromEnvironment('TURN_USERNAME');
  static const String _turnCredential = String.fromEnvironment(
    'TURN_CREDENTIAL',
  );

  @visibleForTesting
  static int Function()? clockOverride;

  /// Override khusus pengujian untuk mensimulasikan build rilis (`false`) atau
  /// debug (`true`). Pada build rilis AOT, `kDebugMode` adalah `const false`
  /// sehingga cabang `openrelay.metered.ca` ter-tree-shake sepenuhnya.
  @visibleForTesting
  static bool? allowOpenRelayFallbackOverride;

  static int _nowEpoch() =>
      clockOverride?.call() ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000);

  /// Entri TURN dinamis hasil cetak Edge Function (Cloudflare), diisi oleh
  /// TurnCredentialsService saat pengambilan berhasil.
  static Map<String, dynamic>? _dynamicTurnEntry;
  static int? _dynamicTurnExpiresAtEpoch;

  /// Notifier versi ketersediaan TURN dinamis agar UI (mis. SettingsScreen)
  /// dapat memperbarui status saklar Anti-IP Leak secara reaktif.
  static final ValueNotifier<int> dynamicTurnVersion = ValueNotifier<int>(0);

  static bool _hasValidStaticTurnConfig() {
    final lower = _turnUrl.trim().toLowerCase();
    final hasScheme = lower.startsWith('turn:') || lower.startsWith('turns:');
    return hasScheme &&
        _turnUsername.trim().isNotEmpty &&
        _turnCredential.trim().isNotEmpty;
  }

  /// Memeriksa apakah server TURN statis (`--dart-define=TURN_URL`) terkonfigurasi valid.
  static bool get hasTurnServer => _hasValidStaticTurnConfig();

  static Map<String, dynamic>? get _activeDynamicTurnEntry {
    final entry = _dynamicTurnEntry;
    if (entry == null) return null;
    final expiresAt = _dynamicTurnExpiresAtEpoch;
    if (expiresAt != null && _nowEpoch() >= expiresAt) {
      // Evict diam-diam saat kedaluwarsa tanpa notify selama build/getter.
      _dynamicTurnEntry = null;
      _dynamicTurnExpiresAtEpoch = null;
      return null;
    }
    return entry;
  }

  /// Memeriksa apakah entri TURN dinamis (Cloudflare) tersedia dan belum kedaluwarsa.
  static bool get hasDynamicTurn => _activeDynamicTurnEntry != null;

  /// Memeriksa apakah setidaknya satu sumber TURN privat (statis atau Cloudflare) aktif.
  static bool get hasAnyTurnServer => hasTurnServer || hasDynamicTurn;

  /// Menyimpan entri TURN dinamis beserta waktu kedaluwarsanya (epoch detik).
  static void setDynamicTurnEntry(
    Map<String, dynamic>? entry, {
    int? expiresAtEpoch,
  }) {
    if (entry == null) {
      clearDynamicTurnEntry();
      return;
    }
    if (expiresAtEpoch != null && _nowEpoch() >= expiresAtEpoch) {
      clearDynamicTurnEntry();
      return;
    }
    _dynamicTurnEntry = entry;
    _dynamicTurnExpiresAtEpoch = expiresAtEpoch;
    dynamicTurnVersion.value++;
  }

  /// Menghapus entri TURN dinamis dari memori (misalnya saat logout atau kedaluwarsa).
  static void clearDynamicTurnEntry() {
    final hadEntry =
        _dynamicTurnEntry != null || _dynamicTurnExpiresAtEpoch != null;
    _dynamicTurnEntry = null;
    _dynamicTurnExpiresAtEpoch = null;
    if (hadEntry) {
      dynamicTurnVersion.value++;
    }
  }

  /// Menormalisasi entri TURN privat dinamis dan memastikan memiliki minimal
  /// satu URL `turn:`/`turns:` valid beserta `username` dan `credential`.
  static Map<String, dynamic>? _normalizePrivateTurnEntry(
    Map<String, dynamic>? rawEntry, {
    required bool stripStun,
  }) {
    if (rawEntry == null) return null;
    final username = rawEntry['username'];
    final credential = rawEntry['credential'];
    if (username is! String || username.trim().isEmpty) return null;
    if (credential is! String || credential.trim().isEmpty) return null;

    final rawUrls = rawEntry['urls'];
    final List<String> extractedUrls;
    if (rawUrls is List) {
      extractedUrls = rawUrls
          .map((e) => e?.toString() ?? '')
          .toList(growable: false);
    } else if (rawUrls is String) {
      extractedUrls = <String>[rawUrls];
    } else {
      return null;
    }

    final prioritized = prioritizeUdpTurnUrls(
      extractedUrls,
      stripStun: stripStun,
    );
    final hasTurnUrl = prioritized.any((u) {
      final lower = u.toLowerCase();
      return lower.startsWith('turn:') || lower.startsWith('turns:');
    });
    if (!hasTurnUrl) return null;

    return Map<String, dynamic>.from(rawEntry)..['urls'] = prioritized;
  }

  /// Memeriksa apakah terdapat server TURN privat (statis atau dinamis valid)
  /// yang siap dipakai untuk `relayOnly`.
  ///
  /// Bila [includeCachedDynamic] bernilai `false`, hanya [dynamicTurn] yang
  /// diberikan secara eksplisit atau TURN statis yang diperhitungkan (mencegah
  /// race condition saat kredensial TURN tiba terlambat sesudah timeout).
  static bool hasUsablePrivateTurn({
    Map<String, dynamic>? dynamicTurn,
    bool includeCachedDynamic = true,
  }) {
    final candidate =
        dynamicTurn ?? (includeCachedDynamic ? _activeDynamicTurnEntry : null);
    if (_normalizePrivateTurnEntry(candidate, stripStun: true) != null) {
      return true;
    }
    return _hasValidStaticTurnConfig();
  }

  /// Menentukan kebijakan panggilan fail-closed untuk saklar Anti-IP Leak.
  static RelayCallDecision evaluateRelayCallPolicy({
    required bool userRequestedRelay,
    Map<String, dynamic>? dynamicTurn,
    bool includeCachedDynamic = true,
  }) {
    if (!userRequestedRelay) {
      return RelayCallDecision.directAllowed;
    }
    if (hasUsablePrivateTurn(
      dynamicTurn: dynamicTurn,
      includeCachedDynamic: includeCachedDynamic,
    )) {
      return RelayCallDecision.relayEnforced;
    }
    return RelayCallDecision.abortNoPrivateTurn;
  }

  /// Memperluas URL TURN statis menjadi varian UDP + TCP bila belum menyertakan
  /// parameter `transport=`, agar panggilan relay tetap dapat tersambung ketika
  /// UDP port 443 diblokir/difilter operator seluler (Temuan #18).
  static List<String> buildStaticTurnUrls(String rawTurnUrl) {
    final trimmed = rawTurnUrl.trim();
    if (trimmed.isEmpty) {
      return const <String>[];
    }
    if (trimmed.toLowerCase().contains('transport=')) {
      return <String>[trimmed];
    }
    final sep = trimmed.contains('?') ? '&' : '?';
    return <String>[trimmed, '$trimmed${sep}transport=tcp'];
  }

  /// Mengidentifikasi sumber server TURN aktif pada konfigurasi ICE final:
  /// `'cloudflare'`, `'static'`, `'openrelay'` (debug only), atau `'none'`.
  static String describeTurnSource(Map<String, dynamic> configuration) {
    final rawServers = configuration['iceServers'];
    if (rawServers is! List) {
      return 'none';
    }
    final turnUrls = <String>[];
    for (final entry in rawServers) {
      if (entry is! Map) continue;
      final rawUrls = entry['urls'];
      if (rawUrls is String) {
        final lower = rawUrls.trim().toLowerCase();
        if (lower.startsWith('turn:') || lower.startsWith('turns:')) {
          turnUrls.add(lower);
        }
      } else if (rawUrls is List) {
        for (final item in rawUrls) {
          final lower = item?.toString().trim().toLowerCase() ?? '';
          if (lower.startsWith('turn:') || lower.startsWith('turns:')) {
            turnUrls.add(lower);
          }
        }
      }
    }
    if (turnUrls.isEmpty) {
      return 'none';
    }
    if (turnUrls.any((u) => u.contains('turn.cloudflare.com'))) {
      return 'cloudflare';
    }
    if (kDebugMode && turnUrls.any((u) => u.contains('openrelay.metered.ca'))) {
      return 'openrelay';
    }
    return 'static';
  }

  /// Ukuran kolam kandidat ICE kecil untuk mempercepat gathering pada Android/desktop
  /// (diabaikan aman di iOS oleh `flutter_webrtc` 1.8.0).
  static const int defaultIceCandidatePoolSize = 2;

  /// Daftar STUN ringkas (1 Google + 1 Cloudflare) untuk menghindari paket UDP gathering mubazir.
  static const List<String> defaultStunUrls = <String>[
    'stun:stun.l.google.com:19302',
    'stun:stun.cloudflare.com:3478',
  ];

  /// Mengurutkan URL TURN agar UDP didahulukan sebelum TCP lalu TLS (`turns:`),
  /// tanpa pernah membuang URL fallback TCP/TLS. Bila [stripStun] bernilai `true`,
  /// entri `stun:` ikut disaring (mis. untuk mode Anti-IP Leak `relayOnly`).
  static List<String> prioritizeUdpTurnUrls(
    List<String> urls, {
    bool stripStun = false,
  }) {
    final turnUdp = <String>[];
    final turnTcp = <String>[];
    final turnsTls = <String>[];
    final others = <String>[];

    for (final raw in urls) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      final lower = trimmed.toLowerCase();
      if (lower.startsWith('stun:')) {
        if (!stripStun) {
          others.add(trimmed);
        }
        continue;
      }
      if (lower.startsWith('turns:')) {
        turnsTls.add(trimmed);
      } else if (lower.startsWith('turn:')) {
        if (lower.contains('transport=tcp')) {
          turnTcp.add(trimmed);
        } else {
          turnUdp.add(trimmed);
        }
      } else {
        others.add(trimmed);
      }
    }

    return <String>[...turnUdp, ...turnTcp, ...turnsTls, ...others];
  }

  /// Membangun konfigurasi ICE servers terpusat.
  /// Prioritas: Cloudflare dynamic TURN > TURN statis (`--dart-define`) >
  /// fallback `openrelay` (KHUSUS `kDebugMode` dan bukan `relayOnly`).
  ///
  /// Jika [relayOnly] bernilai `true`:
  /// - Hanya jalur TURN relay privat yang diizinkan (STUN & `openrelay` dilarang).
  /// - Jika tidak ada TURN privat yang valid, melempar [RelayTurnUnavailableException]
  ///   (fail-closed).
  static Map<String, dynamic> buildIceConfiguration({
    bool relayOnly = false,
    Map<String, dynamic>? dynamicTurn,
    bool includeCachedDynamic = true,
  }) {
    final iceServers = <Map<String, dynamic>>[
      if (!relayOnly) {'urls': List<String>.from(defaultStunUrls)},
    ];

    final effectiveDynamicTurn =
        dynamicTurn ?? (includeCachedDynamic ? _activeDynamicTurnEntry : null);
    final normalizedDynamicEntry = _normalizePrivateTurnEntry(
      effectiveDynamicTurn,
      stripStun: relayOnly,
    );

    if (normalizedDynamicEntry != null) {
      // Prioritas 1: TURN Cloudflare dinamis hasil cetak Edge Function (UDP lebih dulu).
      iceServers.add(normalizedDynamicEntry);
    } else if (_hasValidStaticTurnConfig()) {
      // Prioritas 2: TURN statis dari --dart-define (UDP default + fallback TCP).
      iceServers.add({
        'urls': buildStaticTurnUrls(_turnUrl),
        'username': _turnUsername.trim(),
        'credential': _turnCredential.trim(),
      });
    } else if (relayOnly) {
      // Fail-closed: Anti-IP Leak dilarang jatuh ke openrelay maupun mode 'all'.
      throw const RelayTurnUnavailableException();
    } else if (kDebugMode && (allowOpenRelayFallbackOverride ?? true)) {
      // Prioritas 3 (DEV/DEBUG ONLY): fallback relay publik sementara.
      // Ter-tree-shake sepenuhnya pada build rilis (kDebugMode == const false).
      iceServers.addAll(const [
        {
          'urls': 'turn:openrelay.metered.ca:80',
          'username': 'openrelayproject',
          'credential': 'openrelayproject',
        },
        {
          'urls': 'turn:openrelay.metered.ca:443',
          'username': 'openrelayproject',
          'credential': 'openrelayproject',
        },
        {
          'urls': 'turn:openrelay.metered.ca:443?transport=tcp',
          'username': 'openrelayproject',
          'credential': 'openrelayproject',
        },
      ]);
    }

    final config = <String, dynamic>{
      'iceServers': iceServers,
      'sdpSemantics': 'unified-plan',
      'iceCandidatePoolSize': defaultIceCandidatePoolSize,
    };

    if (relayOnly) {
      config['iceTransportPolicy'] = 'relay';
    }

    return config;
  }

  @visibleForTesting
  static void resetForTest() {
    clockOverride = null;
    allowOpenRelayFallbackOverride = null;
    clearDynamicTurnEntry();
  }
}
