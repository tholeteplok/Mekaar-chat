import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:crypto/crypto.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'supabase_service.dart';

final updateServiceProvider = Provider<UpdateService>((ref) {
  return UpdateService();
});

/// Hasil mentah pengambilan metadata rilis dari Edge Function atau GitHub API.
class ReleaseFetchResult {
  final int statusCode;
  final String body;
  final Map<String, String> headers;

  const ReleaseFetchResult({
    required this.statusCode,
    required this.body,
    this.headers = const {},
  });
}

/// Kebijakan versi minimum didukung dari backend (U-04)
class AppUpdatePolicy {
  final String minSupportedVersion;
  final DateTime? gracePeriodUntil;
  final String? mandatoryNotice;

  const AppUpdatePolicy({
    required this.minSupportedVersion,
    this.gracePeriodUntil,
    this.mandatoryNotice,
  });

  factory AppUpdatePolicy.fromJson(Map<String, dynamic> json) {
    final minVer = (json['min_supported_version'] as String? ?? '').trim();
    final graceRaw = (json['grace_period_until'] as String? ?? '').trim();
    final noticeRaw = (json['mandatory_notice'] as String? ?? '').trim();
    return AppUpdatePolicy(
      minSupportedVersion: minVer.isNotEmpty ? minVer : '1.0.0+1',
      gracePeriodUntil:
          graceRaw.isNotEmpty ? DateTime.tryParse(graceRaw)?.toUtc() : null,
      mandatoryNotice: noticeRaw.isNotEmpty ? noticeRaw : null,
    );
  }
}

/// Model data status pembaruan aplikasi
class AppUpdateInfo {
  final bool hasUpdate;
  final String currentVersion;
  final String latestVersion;
  final String releaseName;
  final String releaseNotes;
  final String downloadUrl;
  final String htmlUrl;
  final String matchedAbi;
  final int downloadSizeBytes;
  final String formattedSize;
  final DateTime? publishedAt;
  final String? expectedSha256;
  final bool isInAppInstallSupported;
  final bool isMandatory;
  final String? minSupportedVersion;
  final DateTime? gracePeriodUntil;
  final String? mandatoryNotice;
  final String? errorMessage;

  const AppUpdateInfo({
    required this.hasUpdate,
    required this.currentVersion,
    required this.latestVersion,
    required this.releaseName,
    required this.releaseNotes,
    required this.downloadUrl,
    required this.htmlUrl,
    this.matchedAbi = 'universal',
    this.downloadSizeBytes = 0,
    this.formattedSize = '',
    this.publishedAt,
    this.expectedSha256,
    this.isInAppInstallSupported = true,
    this.isMandatory = false,
    this.minSupportedVersion,
    this.gracePeriodUntil,
    this.mandatoryNotice,
    this.errorMessage,
  });

  factory AppUpdateInfo.upToDate(String currentVersion) {
    return AppUpdateInfo(
      hasUpdate: false,
      currentVersion: currentVersion,
      latestVersion: currentVersion,
      releaseName: '',
      releaseNotes: '',
      downloadUrl: '',
      htmlUrl: 'https://github.com/tholeteplok/Mekaar_chat/releases',
    );
  }

  factory AppUpdateInfo.error(String currentVersion, String message) {
    return AppUpdateInfo(
      hasUpdate: false,
      currentVersion: currentVersion,
      latestVersion: currentVersion,
      releaseName: '',
      releaseNotes: '',
      downloadUrl: '',
      htmlUrl: 'https://github.com/tholeteplok/Mekaar_chat/releases',
      errorMessage: message,
    );
  }
}

/// Hasil pengecekan ketersediaan ruang kosong penyimpanan sebelum mengunduh APK (U-10).
class StorageSpaceCheckResult {
  final bool hasEnoughSpace;
  final int requiredBytes;
  final int? availableBytes;
  final String? errorMessage;

  const StorageSpaceCheckResult({
    required this.hasEnoughSpace,
    required this.requiredBytes,
    this.availableBytes,
    this.errorMessage,
  });
}

/// Catatan rilis untuk lembaran "Apa yang baru" sekali tampil pasca-pembaruan (U-10).
class PostUpdateWhatsNew {
  final String version;
  final String previousVersion;
  final String releaseNotes;

  const PostUpdateWhatsNew({
    required this.version,
    required this.previousVersion,
    required this.releaseNotes,
  });
}

class UpdateService {
  static const String _repoOwner = 'tholeteplok';
  static const String _repoName = 'Mekaar_chat';
  static const String productionPackageName = 'com.mekaar.app';
  static const String _githubApiUrl =
      'https://api.github.com/repos/$_repoOwner/$_repoName/releases/latest';
  static const MethodChannel _installerChannel =
      MethodChannel('com.mekaar.mekaar_chat/installer');

  static const String prefHighestSeenVersionKey =
      'mekaar_update_highest_seen_version';
  static const String prefLastReleasePublishedAtKey =
      'mekaar_update_last_published_at';
  static const String prefLastReleaseCheckedAtKey =
      'mekaar_update_last_checked_at';
  static const String prefSnoozeUntilKey = 'mekaar_update_snooze_until';
  static const String prefSnoozedVersionKey = 'mekaar_update_snoozed_version';
  static const String prefLastRunVersionKey = 'mekaar_update_last_run_version';
  static const String prefCachedReleaseNotesVersionKey =
      'mekaar_update_cached_notes_version';
  static const String prefCachedReleaseNotesBodyKey =
      'mekaar_update_cached_notes_body';

  static const Duration defaultSnoozeDuration = Duration(hours: 12);
  static const Duration defaultMaxMetadataAge = Duration(days: 180);
  static const Duration defaultAutoCheckInterval = Duration(minutes: 5);
  static const int minStorageMarginBytes = 100 * 1024 * 1024; // 100 MB
  static const double storageMarginRatio = 0.10; // 10%

  static final RegExp _sha256HexPattern = RegExp(r'^[a-f0-9]{64}$');

  /// Menghitung total ruang penyimpanan yang dibutuhkan untuk mengunduh APK
  /// (sisa byte yang belum terunduh + margin max(10%, 100 MB)) (U-10).
  static int computeRequiredStorageBytes({
    required int expectedTotalBytes,
    int existingBytes = 0,
  }) {
    if (expectedTotalBytes <= 0) return 0;
    final clampedExisting = math.max(0, existingBytes);
    final remainingBytes = math.max(0, expectedTotalBytes - clampedExisting);
    final margin = math.max(
      (expectedTotalBytes * storageMarginRatio).ceil(),
      minStorageMarginBytes,
    );
    return remainingBytes + margin;
  }

  /// Memformat jumlah byte ke satuan MB 1 desimal agar perbandingan mudah dibaca.
  static String formatBytesMb(int bytes) {
    final safeBytes = math.max(0, bytes);
    final mb = safeBytes / (1024 * 1024);
    return '${mb.toStringAsFixed(1)} MB';
  }

  Future<String?> _safeUpdateDirPath() async {
    try {
      return (await _getUpdateDir()).path;
    } catch (_) {
      return null;
    }
  }

  /// Mengambil sisa ruang penyimpanan tersedia dalam byte melalui platform channel
  /// Android tanpa izin sistem baru. Mengembalikan `null` jika tidak didukung/gagal (fail-open).
  Future<int?> getAvailableStorageBytes({String? directoryPath}) async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      final result = await _installerChannel.invokeMethod<num>(
        'getAvailableStorageBytes',
        directoryPath != null ? {'path': directoryPath} : null,
      );
      return result?.toInt();
    } catch (_) {
      return null;
    }
  }

  /// Memeriksa kecukupan ruang kosong penyimpanan sebelum memulai/melanjutkan
  /// unduhan APK pembaruan (U-10).
  Future<StorageSpaceCheckResult> checkStorageSpaceForUpdate({
    required int expectedTotalBytes,
    int existingBytes = 0,
    int? availableBytesOverride,
  }) async {
    final requiredBytes = computeRequiredStorageBytes(
      expectedTotalBytes: expectedTotalBytes,
      existingBytes: existingBytes,
    );
    if (requiredBytes <= 0) {
      return const StorageSpaceCheckResult(
        hasEnoughSpace: true,
        requiredBytes: 0,
      );
    }

    final availableBytes = availableBytesOverride ??
        await getAvailableStorageBytes(
          directoryPath: await _safeUpdateDirPath(),
        );
    if (availableBytes == null) {
      return StorageSpaceCheckResult(
        hasEnoughSpace: true,
        requiredBytes: requiredBytes,
      );
    }

    if (availableBytes >= requiredBytes) {
      return StorageSpaceCheckResult(
        hasEnoughSpace: true,
        requiredBytes: requiredBytes,
        availableBytes: availableBytes,
      );
    }

    final shortfall = requiredBytes - availableBytes;
    return StorageSpaceCheckResult(
      hasEnoughSpace: false,
      requiredBytes: requiredBytes,
      availableBytes: availableBytes,
      errorMessage:
          'Ruang penyimpanan tidak mencukupi untuk mengunduh pembaruan. '
          'Dibutuhkan sekitar ${formatBytesMb(requiredBytes)}, '
          'tersedia ${formatBytesMb(availableBytes)}. '
          'Kosongkan minimal ${formatBytesMb(shortfall)} lalu coba lagi.',
    );
  }

  /// Menyimpan catatan rilis untuk versi target agar dapat ditampilkan sekali
  /// pada lembaran "Apa yang baru" setelah aplikasi diperbarui (U-10).
  Future<void> cacheReleaseNotesForVersion({
    required String version,
    required String releaseNotes,
    SharedPreferences? prefsOverride,
  }) async {
    final cleanVersion = _sanitizeVersion(version);
    final trimmedNotes = releaseNotes.trim();
    if (cleanVersion.isEmpty || trimmedNotes.isEmpty) return;
    try {
      final prefs = prefsOverride ?? await SharedPreferences.getInstance();
      await prefs.setString(prefCachedReleaseNotesVersionKey, cleanVersion);
      await prefs.setString(prefCachedReleaseNotesBodyKey, trimmedNotes);
    } catch (_) {
      // Abaikan kegagalan persistence lokal
    }
  }

  /// Memeriksa apakah aplikasi baru saja naik versi dibanding sesi sebelumnya.
  /// Mengembalikan payload "Apa yang baru" maksimal **sekali** per peningkatan versi,
  /// atau `null` pada fresh install / versi sama (U-10).
  Future<PostUpdateWhatsNew?> checkAndConsumePostUpdateWhatsNew({
    String? currentVersionOverride,
    SharedPreferences? prefsOverride,
  }) async {
    try {
      final currentVersion = _sanitizeVersion(
        currentVersionOverride ?? await getCurrentVersion(),
      );
      if (currentVersion.isEmpty) return null;

      final prefs = prefsOverride ?? await SharedPreferences.getInstance();
      final lastRunRaw = prefs.getString(prefLastRunVersionKey)?.trim();

      // Fresh install: catat versi berjalan saat ini secara diam-diam.
      if (lastRunRaw == null || lastRunRaw.isEmpty) {
        await prefs.setString(prefLastRunVersionKey, currentVersion);
        return null;
      }

      final lastRunClean = _sanitizeVersion(lastRunRaw);
      if (!isNewerVersion(currentVersion, lastRunClean)) {
        return null;
      }

      // Segera catat versi baru sebelum menampilkan sheet agar dijamin 1x tampil.
      await prefs.setString(prefLastRunVersionKey, currentVersion);

      final cachedVersion = _sanitizeVersion(
        prefs.getString(prefCachedReleaseNotesVersionKey) ?? '',
      );
      final cachedBody =
          prefs.getString(prefCachedReleaseNotesBodyKey)?.trim() ?? '';

      final cachedSemver = _normalizeSemverCore(cachedVersion);
      final currentSemver = _normalizeSemverCore(currentVersion);
      final notes =
          (cachedSemver.isNotEmpty &&
              cachedSemver == currentSemver &&
              cachedBody.isNotEmpty)
          ? cachedBody
          : 'Pembaruan stabilitas, performa, dan penguatan keamanan aplikasi Mekaar.';

      return PostUpdateWhatsNew(
        version: currentVersion,
        previousVersion: lastRunClean.isNotEmpty ? lastRunClean : lastRunRaw,
        releaseNotes: notes,
      );
    } catch (_) {
      return null;
    }
  }

  /// Mengambil kebijakan versi minimum didukung dari Supabase (`get_app_update_policy`).
  /// Mengembalikan null jika Supabase belum diinisialisasi atau panggilan gagal (fail-open).
  Future<AppUpdatePolicy?> fetchServerUpdatePolicy() async {
    if (!SupabaseService.isInitialized) return null;
    try {
      final raw = await Supabase.instance.client.rpc('get_app_update_policy');
      if (raw is Map<String, dynamic>) {
        return AppUpdatePolicy.fromJson(raw);
      }
      if (raw is Map) {
        return AppUpdatePolicy.fromJson(Map<String, dynamic>.from(raw));
      }
    } catch (_) {
      // Abaikan jika offline / RPC belum terpasang di lingkungan dev
    }
    return null;
  }

  /// Mengevaluasi apakah pembaruan bersifat wajib berdasarkan floor `minSupportedVersion`
  /// dan opsional `gracePeriodUntil` (U-04).
  bool evaluateIsMandatory({
    required String currentVersion,
    required AppUpdatePolicy? policy,
    DateTime? nowOverride,
  }) {
    if (policy == null) return false;
    final cleanMin = _sanitizeVersion(policy.minSupportedVersion);
    if (cleanMin.isEmpty) return false;

    final isBelowFloor = isNewerVersion(cleanMin, currentVersion);
    if (!isBelowFloor) return false;

    final graceUntil = policy.gracePeriodUntil;
    if (graceUntil != null) {
      final now = (nowOverride ?? DateTime.now()).toUtc();
      if (now.isBefore(graceUntil.toUtc())) {
        return false;
      }
    }
    return true;
  }

  /// Memvalidasi kebaruan dan monotonisitas metadata rilis GitHub (U-05 Anti-Freeze & Anti-Replay).
  /// Mengembalikan `null` jika valid, atau pesan kesalahan bahasa Indonesia jika terindikasi
  /// rollback metadata rilis, freeze terhadap kebijakan server, maupun metadata terlalu usang.
  Future<String?> validateAndRecordReleaseMetadata({
    required String releaseVersion,
    required DateTime? publishedAt,
    String? minSupportedVersion,
    DateTime? nowOverride,
    SharedPreferences? prefsOverride,
    Duration? maxMetadataAge = defaultMaxMetadataAge,
  }) async {
    final cleanRelease = _sanitizeVersion(releaseVersion);
    final now = (nowOverride ?? DateTime.now()).toUtc();
    final publishedUtc = publishedAt?.toUtc();

    if (cleanRelease.isEmpty) {
      return 'Metadata rilis tidak memiliki nomor versi yang valid.';
    }

    // 1. Konsistensi terhadap ambang batas minimum server (mencegah CDN/MITM membekukan versi usang)
    if (minSupportedVersion != null && minSupportedVersion.trim().isNotEmpty) {
      final cleanMin = _sanitizeVersion(minSupportedVersion);
      if (cleanMin.isNotEmpty && isNewerVersion(cleanMin, cleanRelease)) {
        return 'Metadata rilis v$cleanRelease lebih rendah dari batas minimum server v$cleanMin '
            '(terindikasi freeze attack).';
      }
    }

    // 2. Tolak timestamp terbit yang terlalu usang atau berada di masa depan
    if (publishedUtc != null) {
      if (publishedUtc.isAfter(now.add(const Duration(hours: 24)))) {
        return 'Waktu terbit metadata rilis tidak valid (berada di masa depan).';
      }
      if (maxMetadataAge != null && now.difference(publishedUtc) > maxMetadataAge) {
        return 'Metadata rilis terlalu lama tidak diperbarui (melebihi batas '
            '${maxMetadataAge.inDays} hari). Silakan periksa halaman rilis resmi.';
      }
    }

    // 3. Monotonisitas terhadap rekam jejak perangkat (Anti-Replay / Anti-Rollback)
    try {
      final prefs = prefsOverride ?? await SharedPreferences.getInstance();
      final highestSeen = prefs.getString(prefHighestSeenVersionKey);
      if (highestSeen != null &&
          highestSeen.trim().isNotEmpty &&
          isNewerVersion(highestSeen, cleanRelease)) {
        return 'Metadata rilis v$cleanRelease mengalami rollback dari versi v$highestSeen '
            'yang sebelumnya pernah terdeteksi.';
      }

      final lastPublishedRaw = prefs.getString(prefLastReleasePublishedAtKey);
      if (lastPublishedRaw != null && publishedUtc != null) {
        final lastPublished = DateTime.tryParse(lastPublishedRaw)?.toUtc();
        if (lastPublished != null && publishedUtc.isBefore(lastPublished)) {
          return 'Timestamp terbit metadata rilis mengalami rollback dari rilis sebelumnya.';
        }
      }

      // Metadata lolos seluruh validasi — perbarui batas monotonic perangkat
      if (highestSeen == null ||
          highestSeen.trim().isEmpty ||
          isNewerVersion(cleanRelease, highestSeen)) {
        await prefs.setString(prefHighestSeenVersionKey, cleanRelease);
      }
      if (publishedUtc != null) {
        await prefs.setString(
          prefLastReleasePublishedAtKey,
          publishedUtc.toIso8601String(),
        );
      }
      await prefs.setString(
        prefLastReleaseCheckedAtKey,
        now.toIso8601String(),
      );
    } catch (_) {
      // Abaikan kegagalan persistence lokal agar tidak memutus alur test tanpa plugin SharedPreferences
    }

    return null;
  }

  /// Menyimpan penundaan ("Ingatkan Nanti") selama 48 jam untuk versi rilis tertentu (U-08).
  Future<void> snoozeUpdatePrompt({
    required String releaseVersion,
    Duration duration = defaultSnoozeDuration,
    DateTime? nowOverride,
    SharedPreferences? prefsOverride,
  }) async {
    final cleanVersion = _sanitizeVersion(releaseVersion);
    if (cleanVersion.isEmpty) return;
    try {
      final prefs = prefsOverride ?? await SharedPreferences.getInstance();
      final now = (nowOverride ?? DateTime.now()).toUtc();
      final until = now.add(duration);
      await prefs.setString(prefSnoozeUntilKey, until.toIso8601String());
      await prefs.setString(prefSnoozedVersionKey, cleanVersion);
    } catch (_) {
      // Abaikan jika penyimpanan lokal belum tersedia
    }
  }

  /// Mengembalikan true jika prompt auto-check masih berada dalam masa tunda untuk versi [releaseVersion].
  /// Jika [isMandatory] bernilai true atau ada versi lebih baru dari versi yang ditunda, snooze otomatis gugur.
  Future<bool> isUpdateSnoozed({
    required String releaseVersion,
    bool isMandatory = false,
    DateTime? nowOverride,
    SharedPreferences? prefsOverride,
  }) async {
    if (isMandatory) return false;
    final cleanRelease = _sanitizeVersion(releaseVersion);
    if (cleanRelease.isEmpty) return false;
    try {
      final prefs = prefsOverride ?? await SharedPreferences.getInstance();
      final untilRaw = prefs.getString(prefSnoozeUntilKey);
      final snoozedVersion = prefs.getString(prefSnoozedVersionKey);
      if (untilRaw == null || snoozedVersion == null) return false;

      final until = DateTime.tryParse(untilRaw)?.toUtc();
      if (until == null) return false;

      final now = (nowOverride ?? DateTime.now()).toUtc();
      if (!now.isBefore(until)) {
        return false;
      }

      if (isNewerVersion(cleanRelease, snoozedVersion)) {
        return false;
      }

      return true;
    } catch (_) {
      return false;
    }
  }

  /// Mengekstrak dan menormalisasi digest SHA-256 dari format API GitHub (`sha256:<hex>`).
  static String? parseSha256Digest(String? rawDigest) {
    if (rawDigest == null) return null;
    var normalized = rawDigest.trim().toLowerCase();
    if (normalized.isEmpty) return null;
    if (normalized.startsWith('sha256:')) {
      normalized = normalized.substring('sha256:'.length).trim();
    }
    return _sha256HexPattern.hasMatch(normalized) ? normalized : null;
  }

  /// Menegakkan skema HTTPS dan allowlist domain resmi GitHub Releases / CDN S3.
  static bool isAllowedDownloadUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.scheme.toLowerCase() != 'https') {
      return false;
    }
    final host = uri.host.toLowerCase();
    if (host.isEmpty) return false;
    if (host == 'github.com' ||
        host == 'api.github.com' ||
        host.endsWith('.github.com') ||
        host.endsWith('.githubusercontent.com')) {
      return true;
    }
    if (host.endsWith('.amazonaws.com') &&
        host.contains('github-production-release-asset')) {
      return true;
    }
    return false;
  }

  /// Menghitung hash SHA-256 berkas secara streaming (hemat memori).
  static Future<String> computeFileSha256(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString().toLowerCase();
  }

  /// Mendapatkan applicationId / packageName saat ini.
  Future<String> getCurrentPackageName() async {
    try {
      final info = await PackageInfo.fromPlatform();
      return info.packageName;
    } catch (_) {
      return '';
    }
  }

  /// Mendapatkan versi aplikasi saat ini dari metadata package info
  Future<String> getCurrentVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      return '${info.version}+${info.buildNumber}';
    } catch (_) {
      return '1.0.0+1';
    }
  }

  /// Mendapatkan daftar ABI arsitektur CPU yang didukung perangkat Android
  Future<List<String>> getSupportedAbis() async {
    if (!Platform.isAndroid) return const ['universal'];
    try {
      final deviceInfo = DeviceInfoPlugin();
      final androidInfo = await deviceInfo.androidInfo;
      return androidInfo.supportedAbis;
    } catch (_) {
      return const ['arm64-v8a', 'armeabi-v7a'];
    }
  }

  /// Format estimasi ukuran APK
  String formatApkSize(int bytes, {bool isSplitAbi = false}) {
    if (bytes <= 0) return isSplitAbi ? '~18 MB' : '~55 MB';
    final mb = bytes / (1024 * 1024);
    if (mb < 30) {
      return '${mb.toStringAsFixed(1)} MB · Hemat ~65%';
    }
    return '${mb.toStringAsFixed(1)} MB';
  }

  /// Mencocokkan asset APK rilis terbaik berdasarkan arsitektur CPU perangkat (ABI)
  Map<String, dynamic>? matchBestApkAsset({
    required List<dynamic> assets,
    required List<String> supportedAbis,
  }) {
    if (assets.isEmpty) return null;

    final apkAssets = assets.where((a) {
      final name = (a['name'] as String? ?? '').toLowerCase();
      return name.endsWith('.apk');
    }).toList();

    if (apkAssets.isEmpty) return null;

    // 1. Cek kecocokan prioritas ABI perangkat (dimulai dari ABI utama misal arm64-v8a)
    for (final abi in supportedAbis) {
      final normalizedAbi = abi.toLowerCase().trim();
      for (final asset in apkAssets) {
        final name = (asset['name'] as String? ?? '').toLowerCase();
        if (name.contains(normalizedAbi)) {
          return {
            'asset': asset,
            'matchedAbi': normalizedAbi,
          };
        }
      }
    }

    // 2. Cek universal APK jika ada
    for (final asset in apkAssets) {
      final name = (asset['name'] as String? ?? '').toLowerCase();
      if (name.contains('universal')) {
        return {
          'asset': asset,
          'matchedAbi': 'universal',
        };
      }
    }

    // 3. Fallback ke APK pertama yang ditemukan
    return {
      'asset': apkAssets.first,
      'matchedAbi': 'universal',
    };
  }

  /// Memeriksa apakah pengecekan pembaruan otomatis perlu dijalankan
  /// berdasarkan batas interval minimal 5 menit (selaras cache Edge Function)
  /// agar versi baru segera terdeteksi tanpa memblokir prompt 12 jam per versi.
  Future<bool> shouldRunAutomaticUpdateCheck({
    Duration minInterval = defaultAutoCheckInterval,
    DateTime? nowOverride,
    SharedPreferences? prefsOverride,
  }) async {
    try {
      final prefs = prefsOverride ?? await SharedPreferences.getInstance();
      final lastCheckedRaw = prefs.getString(prefLastReleaseCheckedAtKey);
      if (lastCheckedRaw == null || lastCheckedRaw.trim().isEmpty) {
        return true;
      }
      final lastChecked = DateTime.tryParse(lastCheckedRaw.trim())?.toUtc();
      if (lastChecked == null) return true;
      final now = (nowOverride ?? DateTime.now()).toUtc();
      return now.difference(lastChecked) >= minInterval;
    } catch (_) {
      return true;
    }
  }

  /// Mengonversi status/header HTTP error menjadi pesan ramah bahasa Indonesia.
  /// Mengenali GitHub HTTP 403/429 rate limit dan menghitung sisa menit reset
  /// dari header `X-RateLimit-Reset` (#17).
  static String formatHttpErrorMessage({
    required int statusCode,
    Map<String, String> headers = const {},
    String? responseBody,
    DateTime? nowOverride,
  }) {
    final normalizedHeaders = <String, String>{
      for (final entry in headers.entries) entry.key.toLowerCase(): entry.value,
    };
    final remaining = normalizedHeaders['x-ratelimit-remaining']?.trim();
    final resetRaw = normalizedHeaders['x-ratelimit-reset']?.trim();
    final bodyLower = (responseBody ?? '').toLowerCase();

    final isRateLimited = statusCode == 429 ||
        (statusCode == 403 &&
            (remaining == '0' ||
                bodyLower.contains('rate limit') ||
                bodyLower.contains('abuse detection')));

    if (isRateLimited) {
      final resetEpochSeconds =
          resetRaw != null ? int.tryParse(resetRaw) : null;
      if (resetEpochSeconds != null) {
        final resetUtc = DateTime.fromMillisecondsSinceEpoch(
          resetEpochSeconds * 1000,
          isUtc: true,
        );
        final nowUtc = (nowOverride ?? DateTime.now()).toUtc();
        final remainingDuration = resetUtc.difference(nowUtc);
        if (!remainingDuration.isNegative && remainingDuration.inSeconds > 0) {
          final minutes =
              math.max(1, (remainingDuration.inSeconds / 60).ceil());
          return 'Batas pengecekan server pembaruan tercapai (HTTP $statusCode). '
              'Coba lagi dalam sekitar $minutes menit.';
        }
      }
      return 'Batas pengecekan server pembaruan tercapai (HTTP $statusCode). '
          'Silakan coba lagi beberapa menit lagi.';
    }

    if (statusCode == 403) {
      return 'Akses ke server pembaruan ditolak sementara (HTTP 403). '
          'Silakan coba lagi nanti atau periksa halaman rilis resmi.';
    }

    return 'Gagal memeriksa pembaruan (HTTP $statusCode)';
  }

  Future<void> _recordLastCheckedAt({
    DateTime? nowOverride,
    SharedPreferences? prefsOverride,
  }) async {
    try {
      final prefs = prefsOverride ?? await SharedPreferences.getInstance();
      final now = (nowOverride ?? DateTime.now()).toUtc();
      await prefs.setString(
        prefLastReleaseCheckedAtKey,
        now.toIso8601String(),
      );
    } catch (_) {
      // Abaikan kegagalan persistence lokal agar mode test tanpa plugin tetap aman
    }
  }

  Future<ReleaseFetchResult?> _fetchFromEdgeFunction() async {
    if (!SupabaseService.isInitialized) return null;
    try {
      final client = Supabase.instance.client;
      if (client.auth.currentSession == null) return null;

      final response = await client.functions
          .invoke('check-latest-release')
          .timeout(const Duration(seconds: 10));

      if (response.status != 200) {
        final data = response.data;
        return ReleaseFetchResult(
          statusCode: response.status,
          body: data is String
              ? data
              : (data != null ? jsonEncode(data) : ''),
        );
      }

      final data = response.data;
      if (data is String) {
        return ReleaseFetchResult(statusCode: 200, body: data);
      }
      if (data is Map) {
        return ReleaseFetchResult(statusCode: 200, body: jsonEncode(data));
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<ReleaseFetchResult> _fetchFromGithubDirect() async {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 10);
    try {
      final uri = Uri.parse(_githubApiUrl);
      final request = await client.getUrl(uri);
      request.headers.set(HttpHeaders.userAgentHeader, 'Mekaar-Chat-App');
      request.headers.set(
        HttpHeaders.acceptHeader,
        'application/vnd.github.v3+json',
      );

      final response = await request.close();
      final responseBody = await response.transform(utf8.decoder).join();
      final headers = <String, String>{};
      response.headers.forEach((name, values) {
        if (values.isNotEmpty) {
          headers[name.toLowerCase()] = values.first;
        }
      });

      return ReleaseFetchResult(
        statusCode: response.statusCode,
        body: responseBody,
        headers: headers,
      );
    } finally {
      client.close();
    }
  }

  /// Memeriksa rilis terbaru via Edge Function proxy (cache 5 menit) dengan
  /// fallback ke GitHub Releases API langsung dan Smart ABI Matching.
  Future<AppUpdateInfo> checkForUpdate({
    String? currentVersionOverride,
    List<String>? supportedAbisOverride,
    String? packageNameOverride,
    bool? isAndroidOverride,
    Future<AppUpdatePolicy?> Function()? policyFetcherOverride,
    Future<ReleaseFetchResult?> Function()? edgeFunctionFetcherOverride,
    Future<ReleaseFetchResult> Function()? githubFetcherOverride,
    SharedPreferences? prefsOverride,
    DateTime? nowOverride,
  }) async {
    final currentVersion = currentVersionOverride ?? await getCurrentVersion();
    final supportedAbis = supportedAbisOverride ?? await getSupportedAbis();
    final isAndroid = isAndroidOverride ?? (!kIsWeb && Platform.isAndroid);
    final packageName = packageNameOverride ?? await getCurrentPackageName();
    final isInAppInstallSupported =
        isAndroid && (packageName.isEmpty || packageName == productionPackageName);

    try {
      final policyFuture = policyFetcherOverride != null
          ? policyFetcherOverride()
          : fetchServerUpdatePolicy();

      ReleaseFetchResult? fetchResult;
      try {
        fetchResult = edgeFunctionFetcherOverride != null
            ? await edgeFunctionFetcherOverride()
            : await _fetchFromEdgeFunction();
      } catch (_) {
        fetchResult = null;
      }

      if (fetchResult == null ||
          (fetchResult.statusCode != 200 && fetchResult.statusCode != 404)) {
        fetchResult = githubFetcherOverride != null
            ? await githubFetcherOverride()
            : await _fetchFromGithubDirect();
      }

      if (fetchResult.statusCode == 200) {
        final json = jsonDecode(fetchResult.body) as Map<String, dynamic>;

        final tagName = (json['tag_name'] as String? ?? '').trim();
        final releaseName = (json['name'] as String? ?? tagName).trim();
        final body = (json['body'] as String? ?? '').trim();
        final htmlUrl = (json['html_url'] as String? ??
                'https://github.com/$_repoOwner/$_repoName/releases')
            .trim();
        final publishedAtStr = json['published_at'] as String?;
        final publishedAt = publishedAtStr != null
            ? DateTime.tryParse(publishedAtStr)
            : null;

        final policy = await policyFuture;

        // Cari URL unduhan APK terbaik sesuai arsitektur CPU (Smart ABI Match)
        String downloadUrl = htmlUrl;
        String matchedAbi = 'universal';
        int downloadSizeBytes = 0;
        String formattedSize = '';
        String? expectedSha256;

        final assets = json['assets'] as List<dynamic>?;
        if (isAndroid && assets != null && assets.isNotEmpty) {
          final matched = matchBestApkAsset(
            assets: assets,
            supportedAbis: supportedAbis,
          );

          if (matched != null) {
            final asset = matched['asset'] as Map<String, dynamic>;
            downloadUrl = asset['browser_download_url'] as String? ?? htmlUrl;
            matchedAbi = matched['matchedAbi'] as String? ?? 'universal';
            downloadSizeBytes = asset['size'] as int? ?? 0;
            formattedSize = formatApkSize(
              downloadSizeBytes,
              isSplitAbi: matchedAbi != 'universal',
            );
            expectedSha256 = parseSha256Digest(asset['digest'] as String?);
          }
        }

        final latestVersionClean = _sanitizeVersion(tagName);
        final freezeError = await validateAndRecordReleaseMetadata(
          releaseVersion: latestVersionClean,
          publishedAt: publishedAt,
          minSupportedVersion: policy?.minSupportedVersion,
          nowOverride: nowOverride,
          prefsOverride: prefsOverride,
        );
        if (freezeError != null) {
          return AppUpdateInfo.error(currentVersion, freezeError);
        }

        final hasUpdate = isNewerVersion(latestVersionClean, currentVersion);
        final isMandatory = hasUpdate &&
            evaluateIsMandatory(
              currentVersion: currentVersion,
              policy: policy,
              nowOverride: nowOverride,
            );

        return AppUpdateInfo(
          hasUpdate: hasUpdate,
          currentVersion: currentVersion,
          latestVersion: tagName.isNotEmpty ? tagName : latestVersionClean,
          releaseName: releaseName,
          releaseNotes: body.isNotEmpty
              ? body
              : 'Pembaruan stabilitas, performa, dan penguatan keamanan aplikasi Mekaar.',
          downloadUrl: downloadUrl,
          htmlUrl: htmlUrl,
          matchedAbi: matchedAbi,
          downloadSizeBytes: downloadSizeBytes,
          formattedSize: formattedSize,
          publishedAt: publishedAt,
          expectedSha256: expectedSha256,
          isInAppInstallSupported: isInAppInstallSupported,
          isMandatory: isMandatory,
          minSupportedVersion: policy?.minSupportedVersion,
          gracePeriodUntil: policy?.gracePeriodUntil,
          mandatoryNotice: policy?.mandatoryNotice,
        );
      } else if (fetchResult.statusCode == 404) {
        // Belum ada rilis publik di GitHub
        await _recordLastCheckedAt(
          nowOverride: nowOverride,
          prefsOverride: prefsOverride,
        );
        return AppUpdateInfo.upToDate(currentVersion);
      } else {
        return AppUpdateInfo.error(
          currentVersion,
          formatHttpErrorMessage(
            statusCode: fetchResult.statusCode,
            headers: fetchResult.headers,
            responseBody: fetchResult.body,
            nowOverride: nowOverride,
          ),
        );
      }
    } catch (e) {
      return AppUpdateInfo.error(
        currentVersion,
        'Tidak dapat terhubung ke server pembaruan: $e',
      );
    }
  }

  /// Mendapatkan direktori penyimpanan berkas APK pembaruan
  Future<Directory> _getUpdateDir() async {
    Directory baseDir;
    try {
      baseDir = await getApplicationSupportDirectory();
    } catch (_) {
      baseDir = await getApplicationDocumentsDirectory();
    }
    final updateDir = Directory('${baseDir.path}/updates');
    if (!await updateDir.exists()) {
      await updateDir.create(recursive: true);
    }
    return updateDir;
  }

  /// Mendapatkan referensi File APK pembaruan di penyimpanan persisten aplikasi (/updates/)
  Future<File> getUpdateFile(String version) async {
    final sanitizedVer =
        _sanitizeVersion(version).replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    final fileName = 'Mekaar-$sanitizedVer.apk';

    final updateDir = await _getUpdateDir();
    final primaryFile = File('${updateDir.path}/$fileName');
    if (await primaryFile.exists()) {
      return primaryFile;
    }

    // Periksa lokasi documents legacy jika berkas sudah ada sebelumnya
    try {
      final docsDir = await getApplicationDocumentsDirectory();
      final legacyFile = File('${docsDir.path}/updates/$fileName');
      if (await legacyFile.exists()) {
        return legacyFile;
      }
    } catch (_) {}

    return primaryFile;
  }

  /// Membersihkan berkas APK versi lama di penyimpanan lokal
  Future<void> cleanupOldApkFiles(String currentKeepVersion) async {
    final sanitizedCurrent = _sanitizeVersion(currentKeepVersion)
        .replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    final currentFileName = 'Mekaar-$sanitizedCurrent.apk';

    void cleanInDir(Directory dir) {
      if (!dir.existsSync()) return;
      try {
        final entities = dir.listSync();
        for (final entity in entities) {
          if (entity is File && entity.path.endsWith('.apk')) {
            final fileName = entity.uri.pathSegments.last;
            if (fileName != currentFileName) {
              try {
                entity.deleteSync();
              } catch (_) {}
            }
          }
        }
      } catch (_) {}
    }

    try {
      final dir = await _getUpdateDir();
      cleanInDir(dir);
    } catch (_) {}

    try {
      final docsDir = await getApplicationDocumentsDirectory();
      cleanInDir(Directory('${docsDir.path}/updates'));
    } catch (_) {}
  }

  /// Menghapus file APK unduhan versi tertentu dari penyimpanan aplikasi
  Future<bool> deleteDownloadedApk(String version) async {
    try {
      final saveFile = await getUpdateFile(version);
      if (await saveFile.exists()) {
        await saveFile.delete();
      }
    } catch (_) {}

    // Periksa lokasi documents legacy
    try {
      final sanitizedVer = _sanitizeVersion(version)
          .replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
      final fileName = 'Mekaar-$sanitizedVer.apk';
      final docsDir = await getApplicationDocumentsDirectory();
      final legacyFile = File('${docsDir.path}/updates/$fileName');
      if (await legacyFile.exists()) {
        await legacyFile.delete();
      }
    } catch (_) {}

    // Periksa cache fallback
    try {
      final baseDir = await getApplicationSupportDirectory();
      final cacheUpdates = Directory('${baseDir.path}/updates');
      if (await cacheUpdates.exists()) {
        final files = cacheUpdates.listSync();
        for (final f in files) {
          if (f is File && f.path.contains(version)) {
            try {
              await f.delete();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}

    return true;
  }

  /// Memeriksa 4 byte pertama berkas untuk signature ZIP (PK\x03\x04)
  Future<bool> _hasValidZipHeader(File file) async {
    try {
      if (!await file.exists() || await file.length() < 4) return false;
      final raf = await file.open(mode: FileMode.read);
      try {
        final header = await raf.read(4);
        return header.length >= 4 &&
            header[0] == 0x50 &&
            header[1] == 0x4B &&
            header[2] == 0x03 &&
            header[3] == 0x04;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  /// Memverifikasi integritas berkas APK (ukuran, ZIP Header/EOCD, SHA-256 opsional,
  /// serta identitas paket & sertifikat penanda tangan native fail-closed di Android).
  Future<bool> verifyApkFile(
    File file, {
    int? expectedBytes,
    String? expectedSha256,
  }) async {
    try {
      if (!await file.exists()) return false;
      final len = await file.length();
      // File APK minimal 1 MB
      if (len < 1024 * 1024) return false;
      if (expectedBytes != null && expectedBytes > 0 && len < expectedBytes) {
        return false;
      }

      final raf = await file.open(mode: FileMode.read);
      try {
        // 1. Verifikasi Local File Header ZIP (PK\x03\x04)
        final header = await raf.read(4);
        if (header.length < 4 ||
            header[0] != 0x50 ||
            header[1] != 0x4B ||
            header[2] != 0x03 ||
            header[3] != 0x04) {
          return false;
        }

        // 2. Verifikasi End of Central Directory Record ZIP (PK\x05\x06) pada 65 KB terakhir
        final searchLen = math.min(len, 65557);
        await raf.setPosition(len - searchLen);
        final tail = await raf.read(searchLen);
        bool hasEocd = false;
        for (int i = 0; i <= tail.length - 4; i++) {
          if (tail[i] == 0x50 &&
              tail[i + 1] == 0x4B &&
              tail[i + 2] == 0x05 &&
              tail[i + 3] == 0x06) {
            hasEocd = true;
            break;
          }
        }
        if (!hasEocd) return false;
      } finally {
        await raf.close();
      }

      // 3. Verifikasi digest SHA-256 terhadap metadata rilis (jika tersedia)
      final normalizedExpectedSha = parseSha256Digest(expectedSha256);
      if (expectedSha256 != null &&
          expectedSha256.trim().isNotEmpty &&
          normalizedExpectedSha == null) {
        return false;
      }
      if (normalizedExpectedSha != null) {
        final actualSha = await computeFileSha256(file);
        if (actualSha != normalizedExpectedSha) {
          debugPrint('[UpdateService] SHA-256 APK tidak cocok ($actualSha != $normalizedExpectedSha)');
          return false;
        }
      }

      // 4. Verifikasi Android PackageParser + identitas paket + sertifikat (fail-closed)
      if (!kIsWeb && Platform.isAndroid) {
        try {
          final isNativeValid = await _installerChannel.invokeMethod<bool>(
            'verifyApk',
            {'filePath': file.path},
          );
          if (isNativeValid != true) {
            return false;
          }
        } catch (e) {
          debugPrint('[UpdateService] Verifikasi native APK gagal (fail-closed): $e');
          return false;
        }
      }

      return true;
    } catch (_) {
      return false;
    }
  }

  /// Memeriksa berapa byte file APK yang sudah tersimpan di penyimpanan persisten untuk versi tertentu
  Future<int> getDownloadedApkBytes(String version) async {
    try {
      final saveFile = await getUpdateFile(version);
      if (await saveFile.exists()) {
        return await saveFile.length();
      }
      return 0;
    } catch (_) {
      return 0;
    }
  }

  /// Memeriksa apakah file APK untuk versi tertentu sudah selesai diunduh 100% dan terverifikasi valid
  Future<bool> isApkFullyDownloaded(
    String version,
    int expectedBytes, {
    String? expectedSha256,
  }) async {
    try {
      final saveFile = await getUpdateFile(version);
      if (!await saveFile.exists()) return false;
      final len = await saveFile.length();
      if (expectedBytes > 0 && len < expectedBytes) {
        return false;
      }
      if (len < 1024 * 1024) {
        await deleteDownloadedApk(version);
        return false;
      }

      // Verifikasi integritas berkas APK (termasuk SHA-256 & sertifikat native bila tersedia)
      final isValid = await verifyApkFile(
        saveFile,
        expectedBytes: expectedBytes,
        expectedSha256: expectedSha256,
      );
      if (!isValid) {
        debugPrint(
            '[UpdateService] Berkas APK $version gagal verifikasi, otomatis menghapus cache...');
        await deleteDownloadedApk(version);
        return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Mengunduh file APK langsung ke penyimpanan persisten aplikasi dengan dukungan Resumable Download (HTTP Range)
  /// dan pemulihan otomatis (Auto-Retry) jika koneksi terputus.
  Future<File> downloadApk({
    required String downloadUrl,
    required String version,
    required void Function(double progress, int receivedBytes, int totalBytes)
        onProgress,
    int? expectedTotalBytes,
    String? expectedSha256,
    int? availableStorageBytesOverride,
  }) async {
    if (!isAllowedDownloadUrl(downloadUrl)) {
      throw Exception('URL unduhan pembaruan tidak valid atau tidak diizinkan.');
    }

    await cleanupOldApkFiles(version);
    final saveFile = await getUpdateFile(version);

    // Periksa file yang sudah ada sebelumnya untuk melanjutkan
    int existingBytes = 0;
    if (await saveFile.exists()) {
      final len = await saveFile.length();
      if (expectedTotalBytes != null &&
          expectedTotalBytes > 0 &&
          len >= expectedTotalBytes) {
        final isValid = await verifyApkFile(
          saveFile,
          expectedBytes: expectedTotalBytes,
          expectedSha256: expectedSha256,
        );
        if (isValid) {
          // File sudah lengkap 100% dan valid di penyimpanan
          onProgress(1.0, len, expectedTotalBytes);
          return saveFile;
        } else {
          // Berkas lama corrupt/tidak terverifikasi, hapus dan mulai baru dari byte 0
          await deleteDownloadedApk(version);
          existingBytes = 0;
        }
      } else {
        // Cek apakah data awal yang sudah ada valid ZIP header PK\x03\x04
        if (len >= 4) {
          final isHeaderValid = await _hasValidZipHeader(saveFile);
          if (!isHeaderValid) {
            await deleteDownloadedApk(version);
            existingBytes = 0;
          } else {
            existingBytes = len;
          }
        } else {
          existingBytes = len;
        }
      }
    }

    // Validasi ruang kosong penyimpanan sebelum membuka koneksi HTTP (U-10)
    if (expectedTotalBytes != null && expectedTotalBytes > 0) {
      final spaceCheck = await checkStorageSpaceForUpdate(
        expectedTotalBytes: expectedTotalBytes,
        existingBytes: existingBytes,
        availableBytesOverride: availableStorageBytesOverride,
      );
      if (!spaceCheck.hasEnoughSpace && spaceCheck.errorMessage != null) {
        throw Exception(spaceCheck.errorMessage!);
      }
    }

    int retryCount = 0;
    const maxRetries = 3;

    while (true) {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 20);
      client.idleTimeout = const Duration(seconds: 35);
      client.autoUncompress = false;
      IOSink? sink;

      try {
        if (await saveFile.exists()) {
          existingBytes = await saveFile.length();
        } else {
          existingBytes = 0;
        }

        var currentUrl = downloadUrl;
        HttpClientResponse? response;

        // Tangani redirect chain (301, 302, 303, 307, 308) seperti GitHub S3 AWS CDN
        // sambil memastikan setiap hop tetap HTTPS pada domain yang diizinkan (U-06).
        for (int i = 0; i < 6; i++) {
          if (!isAllowedDownloadUrl(currentUrl)) {
            throw Exception('Redirect unduhan ditolak karena skema atau host tidak aman.');
          }
          final currentUri = Uri.parse(currentUrl);
          final request = await client.getUrl(currentUri);
          request.headers.set(HttpHeaders.userAgentHeader, 'Mekaar-Chat-App');
          request.headers.set(HttpHeaders.acceptHeader, '*/*');
          request.followRedirects = false;

          // Kirim header Range jika sudah memiliki sebagian data
          if (existingBytes > 0) {
            request.headers
                .set(HttpHeaders.rangeHeader, 'bytes=$existingBytes-');
          }

          final res = await request.close();
          if (res.isRedirect ||
              res.statusCode == HttpStatus.movedPermanently ||
              res.statusCode == HttpStatus.found ||
              res.statusCode == HttpStatus.seeOther ||
              res.statusCode == HttpStatus.temporaryRedirect ||
              res.statusCode == HttpStatus.permanentRedirect) {
            final location = res.headers.value(HttpHeaders.locationHeader);
            await res.drain<void>();
            if (location != null && location.isNotEmpty) {
              final nextUrl = currentUri.resolve(location).toString();
              if (!isAllowedDownloadUrl(nextUrl)) {
                throw Exception('Redirect unduhan ditolak karena skema atau host tidak aman.');
              }
              currentUrl = nextUrl;
              continue;
            }
          }
          response = res;
          break;
        }

        if (response == null) {
          throw Exception('Tidak mendapatkan respons dari server pembaruan.');
        }

        final statusCode = response.statusCode;

        // Jika server mengembalikan 416 (Range Not Satisfiable), file mungkin sudah lengkap
        if (statusCode == HttpStatus.requestedRangeNotSatisfiable &&
            existingBytes > 0) {
          onProgress(1.0, existingBytes, expectedTotalBytes ?? existingBytes);
          return saveFile;
        }

        if (statusCode != HttpStatus.ok &&
            statusCode != HttpStatus.partialContent) {
          throw Exception('Gagal mengunduh file APK (HTTP $statusCode)');
        }

        final isPartial = statusCode == HttpStatus.partialContent;
        final headerContentLength = response.contentLength;

        // Kalkulasi total byte efektif
        final int effectiveTotalBytes;
        if (isPartial) {
          effectiveTotalBytes = expectedTotalBytes ??
              (headerContentLength > 0
                  ? existingBytes + headerContentLength
                  : existingBytes);
        } else {
          // Server mengirim dari awal
          effectiveTotalBytes = headerContentLength > 0
              ? headerContentLength
              : (expectedTotalBytes ?? 0);
          existingBytes = 0;
        }

        sink = saveFile.openWrite(
            mode: isPartial ? FileMode.append : FileMode.write);
        int receivedBytes = existingBytes;

        if (effectiveTotalBytes > 0) {
          final initialProgress =
              (receivedBytes / effectiveTotalBytes).clamp(0.0, 1.0);
          onProgress(initialProgress, receivedBytes, effectiveTotalBytes);
        }

        await for (final chunk in response) {
          sink.add(chunk);
          receivedBytes += chunk.length;
          if (effectiveTotalBytes > 0) {
            final progress =
                (receivedBytes / effectiveTotalBytes).clamp(0.0, 1.0);
            onProgress(progress, receivedBytes, effectiveTotalBytes);
          } else {
            onProgress(-1.0, receivedBytes, 0);
          }
        }

        await sink.flush();
        await sink.close();
        sink = null;

        // Validasi kelengkapan byte unduhan
        if (effectiveTotalBytes > 0 && receivedBytes < effectiveTotalBytes) {
          throw Exception(
              'Unduhan terputus sebelum selesai ($receivedBytes dari $effectiveTotalBytes bytes)');
        }

        // Verifikasi integritas file yang baru selesai diunduh
        final isValid = await verifyApkFile(
          saveFile,
          expectedBytes: expectedTotalBytes ?? effectiveTotalBytes,
          expectedSha256: expectedSha256,
        );
        if (!isValid) {
          await deleteDownloadedApk(version);
          throw Exception(
            'Berkas unduhan corrupt atau tidak lengkap. Cache telah dibersihkan, silakan unduh ulang.',
          );
        }

        return saveFile;
      } catch (e) {
        try {
          await sink?.close();
        } catch (_) {}
        sink = null;

        retryCount++;
        if (retryCount <= maxRetries) {
          // Tunggu sebentar lalu coba sambung ulang (auto-retry)
          await Future<void>.delayed(Duration(milliseconds: 1000 * retryCount));
          continue;
        }

        final sanitized = _sanitizeErrorMessage(
          e.toString(),
          existingBytes,
          expectedTotalBytes,
        );
        throw Exception(sanitized);
      } finally {
        client.close();
      }
    }
  }

  /// Membersihkan pesan error unduhan dari string URL teknis AWS yang panjang
  String _sanitizeErrorMessage(
    String rawError,
    int downloadedBytes,
    int? totalBytes,
  ) {
    final downloadedMb = (downloadedBytes / (1024 * 1024)).toStringAsFixed(1);
    final totalMb = (totalBytes != null && totalBytes > 0)
        ? '${(totalBytes / (1024 * 1024)).toStringAsFixed(1)} MB'
        : 'ukuran penuh';

    if (rawError.contains('Connection closed') ||
        rawError.contains('SocketException') ||
        rawError.contains('ClientException') ||
        rawError.contains('TimeoutException') ||
        rawError.contains('HttpException')) {
      return 'Koneksi terputus saat mengunduh ($downloadedMb MB tersimpan dari $totalMb). Anda dapat melanjutkan unduhan kapan saja.';
    }

    final clean = rawError.replaceAll(RegExp(r'\?[^ ]+'), '');
    return clean.replaceFirst('Exception: ', '').trim();
  }

  /// Membuka file APK untuk instalasi melalui Android Package Installer
  Future<bool> installApk(String filePath) async {
    if (!Platform.isAndroid) return false;
    try {
      final result = await _installerChannel.invokeMethod<bool>(
        'installApk',
        {'filePath': filePath},
      );
      return result ?? false;
    } catch (e) {
      debugPrint('[UpdateService] Gagal memanggil installApk: $e');
      return false;
    }
  }

  /// Memeriksa apakah aplikasi memiliki izin memasang APK tidak dikenal (Android 8.0+)
  Future<bool> canRequestPackageInstalls() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      final result =
          await _installerChannel.invokeMethod<bool>('canRequestPackageInstalls');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Membuka pengaturan sistem untuk mengaktifkan izin pemasangan APK
  Future<bool> openInstallPermissionSettings() async {
    if (!Platform.isAndroid) return false;
    try {
      final result = await _installerChannel
          .invokeMethod<bool>('openInstallPermissionSettings');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Menyalin file APK ke folder Download publik Android sebagai fallback
  Future<String?> exportToPublicDownloads(
      String filePath, String fileName) async {
    if (!Platform.isAndroid) return null;
    try {
      final result = await _installerChannel.invokeMethod<String>(
        'exportToPublicDownloads',
        {'filePath': filePath, 'fileName': fileName},
      );
      return result;
    } catch (_) {
      return null;
    }
  }

  /// Membuka aplikasi Pengelola File / Download Manager sistem Android
  Future<bool> openDownloadsFolder() async {
    if (!Platform.isAndroid) return false;
    try {
      final result =
          await _installerChannel.invokeMethod<bool>('openDownloadsFolder');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Membersihkan prefix 'v' dan whitespace dari string versi
  String _sanitizeVersion(String version) {
    var clean = version.trim();
    if (clean.toLowerCase().startsWith('v')) {
      clean = clean.substring(1).trim();
    }
    return clean;
  }

  /// Mengambil bagian SemVer inti tanpa prefix 'v' maupun sufiks '+build'.
  String _normalizeSemverCore(String version) {
    final clean = _sanitizeVersion(version);
    final plusIdx = clean.indexOf('+');
    return plusIdx > 0 ? clean.substring(0, plusIdx).trim() : clean;
  }

  /// Membandingkan dua string SemVer (misal "1.1.0" vs "1.0.0+1")
  /// Mengembalikan true jika [latestVersion] lebih baru daripada [currentVersion].
  bool isNewerVersion(String latestVersion, String currentVersion) {
    final cleanLatest = _sanitizeVersion(latestVersion);
    final cleanCurrent = _sanitizeVersion(currentVersion);

    // Pisahkan versi utama dan build number (misal "1.0.0+1" -> "1.0.0" dan 1)
    final latestParts = cleanLatest.split('+');
    final currentParts = cleanCurrent.split('+');

    final latestSemver = latestParts[0].split('.');
    final currentSemver = currentParts[0].split('.');

    final maxLen = latestSemver.length > currentSemver.length
        ? latestSemver.length
        : currentSemver.length;

    for (int i = 0; i < maxLen; i++) {
      final lNum =
          i < latestSemver.length ? int.tryParse(latestSemver[i]) ?? 0 : 0;
      final cNum =
          i < currentSemver.length ? int.tryParse(currentSemver[i]) ?? 0 : 0;

      if (lNum > cNum) return true;
      if (lNum < cNum) return false;
    }

    // Jika major.minor.patch sama, periksa build number jika ada
    if (latestParts.length > 1 && currentParts.length > 1) {
      final lBuild = int.tryParse(latestParts[1]) ?? 0;
      final cBuild = int.tryParse(currentParts[1]) ?? 0;
      if (lBuild > cBuild) return true;
    }

    return false;
  }

  /// Mem-parsing catatan rilis mentah menjadi daftar item terstruktur ramah pengguna
  List<ReleaseNoteItem> parseReleaseNotes(String rawNotes) {
    final cleanNotes = rawNotes.trim();
    final items = <ReleaseNoteItem>[];

    if (cleanNotes.isNotEmpty) {
      final lines = cleanNotes.split('\n');
      for (final rawLine in lines) {
        var line = rawLine.trim();
        if (line.isEmpty) continue;

        // Bersihkan header markdown dan tautan teknis repositori
        if (line.startsWith('#') ||
            line.toLowerCase().contains('full changelog') ||
            line.toLowerCase().contains('compare/')) {
          continue;
        }

        // Hapus bullet markdown
        if (line.startsWith('- ') || line.startsWith('* ')) {
          line = line.substring(2).trim();
        }

        if (line.isEmpty) continue;

        // Deteksi kategori release
        final lower = line.toLowerCase();
        ReleaseCategory category = ReleaseCategory.general;
        if (lower.startsWith('fix:') || lower.startsWith('fix(')) {
          category = ReleaseCategory.fix;
        } else if (lower.startsWith('feat:') || lower.startsWith('feat(')) {
          category = ReleaseCategory.feat;
        } else if (lower.startsWith('perf:') || lower.startsWith('perf(')) {
          category = ReleaseCategory.perf;
        } else if (lower.startsWith('ui:') ||
            lower.startsWith('ui(') ||
            lower.startsWith('style:') ||
            lower.startsWith('style(')) {
          category = ReleaseCategory.ui;
        } else if (lower.contains('bug') || lower.contains('perbaikan')) {
          category = ReleaseCategory.fix;
        } else if (lower.contains('fitur baru') ||
            lower.contains('fitur') ||
            lower.contains('penambahan')) {
          category = ReleaseCategory.feat;
        } else if (lower.contains('kecepatan') || lower.contains('optimasi')) {
          category = ReleaseCategory.perf;
        } else if (lower.contains('tampilan') || lower.contains('desain')) {
          category = ReleaseCategory.ui;
        }

        // Buang prefix kategori / conventional commit seperti "feat(chat): " atau "Fitur baru: "
        line = line.replaceFirst(
          RegExp(
            r'^(?:fitur\s+baru|[a-zA-Z]+(?:\([^\)]+\))?):\s*',
            caseSensitive: false,
          ),
          '',
        );

        String itemTitle = line;
        String? itemDetail;
        final emDashIdx = line.indexOf(' — ');
        final dashIdx = emDashIdx > 0 ? emDashIdx : line.indexOf(' -- ');
        final sepLen = emDashIdx > 0 ? 3 : 4;
        if (dashIdx > 0) {
          final left = line.substring(0, dashIdx).trim();
          final right = line.substring(dashIdx + sepLen).trim();
          if (left.isNotEmpty && right.isNotEmpty) {
            itemTitle = left;
            itemDetail = right;
          }
        }

        items.add(
          ReleaseNoteItem(
            category: category,
            text: line,
            title: itemTitle,
            detail: itemDetail,
          ),
        );
      }
    }

    if (items.isEmpty) {
      items.add(
        const ReleaseNoteItem(
          category: ReleaseCategory.general,
          text: 'Pembaruan stabilitas, performa, dan penguatan privasi Mekaar.',
        ),
      );
    }

    return items;
  }
}

enum ReleaseCategory { fix, feat, perf, ui, general }

class ReleaseNoteItem {
  final ReleaseCategory category;
  final String text;
  final String title;
  final String? detail;

  const ReleaseNoteItem({
    required this.category,
    required this.text,
    String? title,
    this.detail,
  }) : title = title ?? text;
}
