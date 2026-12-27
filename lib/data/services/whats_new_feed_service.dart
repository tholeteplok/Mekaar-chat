import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/utils/app_version_utils.dart';
import '../../core/utils/whats_new_card_filter.dart';
import '../models/whats_new_feed_model.dart';
import 'database_key_service.dart';
import 'supabase_service.dart';

typedef WhatsNewCatalogFetcher =
    Future<Map<String, dynamic>?> Function(VaultSpace space);

/// Layanan terpusat untuk Feed "Apa yang Baru":
/// - Mengambil katalog dari Supabase (`get_whats_new_feed`) dengan penyaringan
///   berlapis server + klien (`duress` = kosong, `guest` = `all` saja).
/// - Mengunduh media R2 sekali ke cache lokal dengan verifikasi ketat
///   `bytes` + `sha256`; kegagalan verifikasi melewatkan kartu tersebut.
/// - Mengelola penanda terbaca & auto-tampil sekali khusus mode `Master`.
class WhatsNewFeedService {
  static const String prefCachedCatalogKey = 'whats_new_cached_catalog_v1';
  static const String prefCachedHistoryKey = 'whats_new_cached_history_v1';
  static const String prefLastOpenedVersionKey =
      'whats_new_last_opened_version_v1';
  static const String prefAutoShownVersionKey =
      'whats_new_auto_shown_version_v1';
  static const String prefLastSeenInstalledVersionKey =
      'whats_new_last_seen_installed_version_v1';
  static const String cacheSubdirName = 'whats_new_cache';
  static const String allowedMediaHost = 'media.rhytmu.space';
  static const int maxCardsPerRelease = 5;
  static const int maxCachedHistoryReleases = 12;

  static final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

  final http.Client _httpClient;
  final Future<Directory> Function()? _cacheDirProvider;
  final Future<SharedPreferences> Function()? _prefsProvider;
  final WhatsNewCatalogFetcher? _catalogFetcher;
  final Future<String?> Function()? _appVersionProvider;

  WhatsNewFeedService({
    http.Client? httpClient,
    Future<Directory> Function()? cacheDirProvider,
    Future<SharedPreferences> Function()? prefsProvider,
    WhatsNewCatalogFetcher? catalogFetcher,
    Future<String?> Function()? appVersionProvider,
  }) : _httpClient = httpClient ?? http.Client(),
       _cacheDirProvider = cacheDirProvider,
       _prefsProvider = prefsProvider,
       _catalogFetcher = catalogFetcher,
       _appVersionProvider = appVersionProvider;

  /// Membaca versi aplikasi terpasang saat ini (fail-closed: mengembalikan null jika gagal).
  Future<String?> getInstalledAppVersion() async {
    try {
      final provider = _appVersionProvider;
      if (provider != null) {
        return await provider();
      }
      final info = await PackageInfo.fromPlatform();
      return info.version;
    } catch (_) {
      return null;
    }
  }

  /// Menentukan apakah rilis [release] boleh tampil untuk aplikasi versi [installedVersion].
  bool isReleaseEligibleForVersion(
    WhatsNewRelease release,
    String? installedVersion,
  ) {
    if (installedVersion == null) return false;
    return AppVersionUtils.isReleaseEligibleForInstalledVersion(
      releaseVersion: release.version,
      installedVersion: installedVersion,
    );
  }

  Future<SharedPreferences> _getPrefs() {
    final provider = _prefsProvider;
    return provider != null ? provider() : SharedPreferences.getInstance();
  }

  Future<Directory> getCacheDir() async {
    final provider = _cacheDirProvider;
    if (provider != null) {
      final dir = await provider();
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    }
    final supportDir = await getApplicationSupportDirectory();
    final dir = Directory(
      '${supportDir.path}${Platform.pathSeparator}$cacheSubdirName',
    );
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Mengambil katalog feed untuk [space].
  /// - `duress`: selalu mengembalikan `(release: null, isOfflineFallback: false)` tanpa panggilan jaringan.
  /// - `guest`: memanggil mode `'guest'` dan menyaring ketat `audience == all` di klien.
  /// - Offline / error jaringan: fallback ke cache katalog lokal tanpa melempar exception.
  Future<({WhatsNewRelease? release, bool isOfflineFallback})> fetchCatalog({
    required VaultSpace space,
  }) async {
    try {
      final fetcher = _catalogFetcher;
      final raw = fetcher != null
          ? await fetcher(space)
          : await _fetchFromSupabase(space);
      if (raw != null) {
        final parsed = _parseFeedPayload(raw, space: space);
        if (parsed != null && space == VaultSpace.master) {
          final prefs = await _getPrefs();
          await prefs.setString(
            prefCachedCatalogKey,
            jsonEncode(parsed.toJson()),
          );
          await _upsertCachedHistory(prefs, parsed);
        }
        return (release: parsed, isOfflineFallback: false);
      }
    } catch (_) {
      // Offline / server tidak terjangkau: lanjut ke cache lokal
    }

    final cached = await _readCachedRelease(space: space);
    return (release: cached, isOfflineFallback: cached != null);
  }

  Future<Map<String, dynamic>?> _fetchFromSupabase(VaultSpace space) async {
    if (!SupabaseService.isInitialized) return null;
    final mode = space == VaultSpace.guest ? 'guest' : 'master';
    final res = await Supabase.instance.client.rpc(
      'get_whats_new_feed',
      params: {'p_mode': mode},
    );
    if (res is Map) return Map<String, dynamic>.from(res);
    return null;
  }

  WhatsNewRelease? _parseFeedPayload(
    Map<String, dynamic> payload, {
    required VaultSpace space,
  }) {
    final rawRelease = payload['release'];
    if (rawRelease is! Map) return null;
    final releaseMap = Map<String, dynamic>.from(rawRelease);

    final rawCards = (payload['cards'] as List<dynamic>?) ?? const [];
    final cards = <WhatsNewCard>[];
    for (final item in rawCards) {
      if (item is! Map) continue;
      final card = WhatsNewCard.fromJson(Map<String, dynamic>.from(item));
      if (space == VaultSpace.guest &&
          card.audience != WhatsNewAudience.all) {
        continue;
      }
      cards.add(card);
    }
    cards.sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    final capped = cards.take(maxCardsPerRelease).toList();
    return WhatsNewRelease.fromJson(releaseMap, cardsOverride: capped);
  }

  Future<WhatsNewRelease?> _readCachedRelease({
    required VaultSpace space,
  }) async {
    try {
      final prefs = await _getPrefs();
      final rawStr = prefs.getString(prefCachedCatalogKey);
      if (rawStr == null || rawStr.isEmpty) return null;
      final decoded = jsonDecode(rawStr);
      if (decoded is! Map) return null;
      final release = WhatsNewRelease.fromJson(
        Map<String, dynamic>.from(decoded),
      );
      final filteredCards =
          (space == VaultSpace.guest
                  ? release.cards.where((c) => c.audience == WhatsNewAudience.all)
                  : release.cards)
              .take(maxCardsPerRelease)
              .toList();
      return release.copyWith(cards: filteredCards);
    } catch (_) {
      return null;
    }
  }

  /// Mengunduh (bila belum ada di cache) dan memverifikasi integritas berkas
  /// media (`https://`, exact `bytes`, dan `sha256`).
  /// Mengembalikan path lokal jika valid, atau `null` jika gagal/dibatalkan.
  Future<String?> downloadAndVerifyMedia(
    WhatsNewCard card, {
    bool Function()? isCancelled,
  }) async {
    if (isCancelled?.call() == true) return null;

    final uri = Uri.tryParse(card.mediaUrl);
    if (uri == null ||
        uri.scheme.toLowerCase() != 'https' ||
        uri.host.toLowerCase() != allowedMediaHost ||
        uri.path.length <= 1) {
      return null;
    }
    final expectedHash = card.sha256.toLowerCase().trim();
    if (card.bytes <= 0 || !_sha256Pattern.hasMatch(expectedHash)) {
      return null;
    }

    final cacheDir = await getCacheDir();
    final targetPath =
        '${cacheDir.path}${Platform.pathSeparator}$expectedHash.${card.fileExtension}';
    final targetFile = File(targetPath);

    // 1. Cek cache lokal terverifikasi terlebih dahulu (unduh sekali)
    if (await targetFile.exists()) {
      final existingBytes = await targetFile.readAsBytes();
      if (_matchesIntegrity(existingBytes, card.bytes, expectedHash)) {
        return targetFile.path;
      }
      await _safeDelete(targetFile);
    }

    if (isCancelled?.call() == true) return null;

    // 2. Unduh streaming ke berkas sementara .part dengan batas ukuran card.bytes
    final partFile = File('$targetPath.part');
    await _safeDelete(partFile);
    IOSink? sink;
    try {
      final request = http.Request('GET', uri);
      final streamed = await _httpClient.send(request);
      if (isCancelled?.call() == true ||
          streamed.statusCode < 200 ||
          streamed.statusCode >= 300) {
        await _safeDelete(partFile);
        return null;
      }
      final declaredLen = streamed.contentLength;
      if (declaredLen != null && declaredLen > card.bytes) {
        await _safeDelete(partFile);
        return null;
      }

      final activeSink = partFile.openWrite();
      sink = activeSink;
      var receivedBytes = 0;
      await for (final chunk in streamed.stream) {
        receivedBytes += chunk.length;
        if (isCancelled?.call() == true || receivedBytes > card.bytes) {
          await activeSink.close();
          sink = null;
          await _safeDelete(partFile);
          return null;
        }
        activeSink.add(chunk);
      }
      await activeSink.flush();
      await activeSink.close();
      sink = null;

      if (isCancelled?.call() == true || receivedBytes != card.bytes) {
        await _safeDelete(partFile);
        return null;
      }

      final downloadedBytes = await partFile.readAsBytes();
      if (!_matchesIntegrity(downloadedBytes, card.bytes, expectedHash)) {
        await _safeDelete(partFile);
        return null;
      }

      await partFile.rename(targetFile.path);
      return targetFile.path;
    } catch (_) {
      try {
        await sink?.close();
      } catch (_) {}
      await _safeDelete(partFile);
      return null;
    }
  }

  bool _matchesIntegrity(List<int> data, int expectedBytes, String expectedSha) {
    if (data.length != expectedBytes) return false;
    final actualSha = crypto.sha256.convert(data).toString().toLowerCase();
    return actualSha == expectedSha;
  }

  Future<void> _safeDelete(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  /// Memproses seluruh kartu rilis: kartu yang gagal verifikasi dilewati tanpa
  /// menggagalkan kartu lainnya.
  Future<List<WhatsNewCard>> resolveVerifiedCards(
    WhatsNewRelease release, {
    required VaultSpace space,
    String? installedVersion,
    bool Function()? isCancelled,
  }) async {
    if (installedVersion != null &&
        !isReleaseEligibleForVersion(release, installedVersion)) {
      return const [];
    }
    final verified = <WhatsNewCard>[];
    for (final card in release.cards) {
      if (verified.length >= maxCardsPerRelease) break;
      if (isCancelled?.call() == true) break;
      if (isWhatsNewGithubNotesCard(
        captionId: card.captionId,
        captionEn: card.captionEn,
      )) {
        continue;
      }
      if (space == VaultSpace.guest &&
          card.audience != WhatsNewAudience.all) {
        continue;
      }
      final localPath = await downloadAndVerifyMedia(
        card,
        isCancelled: isCancelled,
      );
      if (localPath != null) {
        verified.add(card.copyWith(localFilePath: localPath));
      }
    }
    return verified;
  }

  Future<void> _upsertCachedHistory(
    SharedPreferences prefs,
    WhatsNewRelease release,
  ) async {
    final existing = _decodeHistoryList(prefs.getString(prefCachedHistoryKey));
    final byVersion = <String, WhatsNewRelease>{
      for (final item in existing)
        if (item.version.isNotEmpty) item.version: item,
    };
    if (release.version.isNotEmpty) {
      byVersion[release.version] = release;
    }
    final merged = byVersion.values.toList()
      ..sort((a, b) => a.publishedAt.compareTo(b.publishedAt));
    final trimmed = merged.length > maxCachedHistoryReleases
        ? merged.sublist(merged.length - maxCachedHistoryReleases)
        : merged;
    await prefs.setString(
      prefCachedHistoryKey,
      jsonEncode(trimmed.map((r) => r.toJson()).toList()),
    );
  }

  List<WhatsNewRelease> _decodeHistoryList(String? rawStr) {
    if (rawStr == null || rawStr.isEmpty) return const [];
    try {
      final decoded = jsonDecode(rawStr);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map((m) => WhatsNewRelease.fromJson(Map<String, dynamic>.from(m)))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// Memuat riwayat rilis terverifikasi dari cache lokal (`prefCachedHistoryKey`)
  /// digabungkan dengan [latestRelease] & [latestVerifiedCards], diurutkan
  /// terlama -> terbaru (`publishedAt ASC`).
  Future<List<WhatsNewRelease>> loadVerifiedHistory({
    required WhatsNewRelease? latestRelease,
    required List<WhatsNewCard> latestVerifiedCards,
    required VaultSpace space,
    String? installedVersion,
    bool Function()? isCancelled,
  }) async {
    if (isCancelled?.call() == true) {
      return const [];
    }

    final effectiveInstalledVersion =
        installedVersion ?? await getInstalledAppVersion();
    if (isCancelled?.call() == true || effectiveInstalledVersion == null) {
      return const [];
    }

    final prefs = await _getPrefs();
    final cachedList = _decodeHistoryList(prefs.getString(prefCachedHistoryKey));
    final byVersion = <String, WhatsNewRelease>{
      for (final item in cachedList)
        if (item.version.isNotEmpty &&
            isReleaseEligibleForVersion(item, effectiveInstalledVersion))
          item.version: item,
    };

    final verifiedByVersion = <String, WhatsNewRelease>{};
    if (latestRelease != null &&
        latestRelease.version.isNotEmpty &&
        isReleaseEligibleForVersion(latestRelease, effectiveInstalledVersion)) {
      byVersion[latestRelease.version] = latestRelease;
      if (latestVerifiedCards.isNotEmpty) {
        final filteredLatest = latestVerifiedCards.where((c) {
          if (isWhatsNewGithubNotesCard(
            captionId: c.captionId,
            captionEn: c.captionEn,
          )) {
            return false;
          }
          if (space == VaultSpace.guest && c.audience != WhatsNewAudience.all) {
            return false;
          }
          return true;
        }).toList();
        if (filteredLatest.isNotEmpty) {
          verifiedByVersion[latestRelease.version] = latestRelease.copyWith(
            cards: filteredLatest,
          );
        }
      }
    }

    final sortedEntries = byVersion.values.toList()
      ..sort((a, b) => a.publishedAt.compareTo(b.publishedAt));

    final result = <WhatsNewRelease>[];
    for (final rel in sortedEntries) {
      if (isCancelled?.call() == true) break;
      final already = verifiedByVersion[rel.version];
      if (already != null) {
        result.add(already);
        continue;
      }
      final cards = await resolveVerifiedCards(
        rel,
        space: space,
        installedVersion: effectiveInstalledVersion,
        isCancelled: isCancelled,
      );
      if (isCancelled?.call() == true) break;
      if (cards.isNotEmpty) {
        result.add(rel.copyWith(cards: cards));
      }
    }
    return result;
  }

  /// Mengecek apakah penanda "Baru" masih aktif untuk [releaseVersion] pada [space].
  Future<bool> hasUnreadForRelease({
    required String releaseVersion,
    required VaultSpace space,
  }) async {
    if (releaseVersion.isEmpty) return false;
    final prefs = await _getPrefs();
    final opened = prefs.getString(prefLastOpenedVersionKey);
    return opened != releaseVersion;
  }

  /// Mencatat bahwa pengguna sudah membuka feed [version] (berbagi state akun
  /// di mode `Master` dan `Guest`).
  Future<void> markReleaseOpened({
    required String version,
    required VaultSpace space,
  }) async {
    if (version.isEmpty) return;
    final prefs = await _getPrefs();
    await prefs.setString(prefLastOpenedVersionKey, version);
  }

  /// Mengecek apakah feed memenuhi syarat auto-tampil untuk [releaseVersion]
  /// tanpa mengonsumsi penanda terlebih dahulu.
  Future<bool> isAutoShowEligible({
    required String releaseVersion,
    required VaultSpace space,
  }) async {
    if (releaseVersion.isEmpty) return false;
    final prefs = await _getPrefs();
    return prefs.getString(prefAutoShownVersionKey) != releaseVersion;
  }

  /// Mengecek apakah feed memenuhi syarat auto-tampil khusus saat **upgrade**
  /// dari versi sebelumnya. Pada instalasi baru (*fresh install*), versi saat
  /// ini langsung dicatat sebagai baseline dan mengembalikan `false` agar
  /// pengguna baru tidak diganggu pop-up changelog.
  Future<bool> isAutoShowEligibleOnUpgrade({
    required String installedVersion,
    required String releaseVersion,
    required VaultSpace space,
  }) async {
    if (installedVersion.isEmpty || releaseVersion.isEmpty) return false;
    final prefs = await _getPrefs();
    final lastInstalled = prefs.getString(prefLastSeenInstalledVersionKey);
    if (lastInstalled == null || lastInstalled.isEmpty) {
      await prefs.setString(prefLastSeenInstalledVersionKey, installedVersion);
      await prefs.setString(prefAutoShownVersionKey, releaseVersion);
      return false;
    }
    if (lastInstalled == installedVersion) {
      return false;
    }
    return isAutoShowEligible(releaseVersion: releaseVersion, space: space);
  }

  /// Mencatat penanda auto-tampil hanya setelah penampil benar-benar terbuka.
  Future<void> markAutoShown({
    required String releaseVersion,
    required VaultSpace space,
    String? installedVersion,
  }) async {
    if (releaseVersion.isEmpty) return;
    final prefs = await _getPrefs();
    await prefs.setString(prefAutoShownVersionKey, releaseVersion);
    if (installedVersion != null && installedVersion.isNotEmpty) {
      await prefs.setString(prefLastSeenInstalledVersionKey, installedVersion);
    }
  }

  /// Menjalankan auto-tampil sekali: penanda hanya ditulis jika [openViewer]
  /// berhasil dan mengembalikan `true` (bila gagal/crash sebelum tampil -> utuh).
  Future<bool> runAutoShowOnce({
    required String releaseVersion,
    required VaultSpace space,
    required Future<bool> Function() openViewer,
  }) async {
    if (!await isAutoShowEligible(releaseVersion: releaseVersion, space: space)) {
      return false;
    }
    final presented = await openViewer();
    if (!presented) return false;
    await markAutoShown(releaseVersion: releaseVersion, space: space);
    return true;
  }

  /// Menentukan apakah feed harus auto-tampil sekali sesudah pembaruan terpasang.
  /// Berlaku untuk akun di mode `Master` dan `Guest` (tidak di `Duress`).
  Future<bool> consumeAutoShowIfEligible({
    required String releaseVersion,
    required VaultSpace space,
  }) async {
    if (!await isAutoShowEligible(releaseVersion: releaseVersion, space: space)) {
      return false;
    }
    await markAutoShown(releaseVersion: releaseVersion, space: space);
    return true;
  }
}
