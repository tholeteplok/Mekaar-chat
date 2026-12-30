import 'dart:io';

import 'package:flutter/services.dart' show MissingPluginException;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_sqlcipher/sqflite.dart';

import '../../core/widgets/bubbles/bubble_media_helper.dart';
import 'aegis_shredder_service.dart';
import 'database_key_service.dart';
import 'local_vault_database.dart';
import 'supabase_service.dart';

/// Kategori media cache berdasarkan ekstensi berkas `decrypted_<id>.<ext>`.
enum MediaCacheCategory {
  photos('Foto'),
  videos('Video'),
  audio('Suara'),
  documents('Dokumen & lainnya');

  final String label;
  const MediaCacheCategory(this.label);

  static const Set<String> _photoExts = {'jpg', 'jpeg', 'png', 'webp', 'gif'};
  static const Set<String> _videoExts = {'mp4', 'mov', 'mkv', 'webm'};
  static const Set<String> _audioExts = {'mp3', 'm4a', 'ogg', 'opus', 'wav'};

  static MediaCacheCategory fromFileName(String fileName) {
    final dotIndex = fileName.lastIndexOf('.');
    if (dotIndex == -1 || dotIndex == fileName.length - 1) {
      return MediaCacheCategory.documents;
    }
    final ext = fileName.substring(dotIndex + 1).toLowerCase();
    if (_photoExts.contains(ext)) return MediaCacheCategory.photos;
    if (_videoExts.contains(ext)) return MediaCacheCategory.videos;
    if (_audioExts.contains(ext)) return MediaCacheCategory.audio;
    return MediaCacheCategory.documents;
  }
}

/// Agregat ukuran dan jumlah berkas cache untuk satu kategori media.
class MediaCacheCategoryUsage {
  final int bytes;
  final int fileCount;

  const MediaCacheCategoryUsage({
    required this.bytes,
    required this.fileCount,
  });
}

/// Pilihan interval pembersihan otomatis cache media terdekripsi (`Item 3`).
enum AutoCacheCleanInterval {
  oneDay(1, 'Setelah 1 hari'),
  oneWeek(7, 'Setelah 1 minggu'),
  oneMonth(30, 'Setelah 1 bulan'),
  never(0, 'Tidak pernah (manual saja)');

  final int days;
  final String label;
  const AutoCacheCleanInterval(this.days, this.label);

  static AutoCacheCleanInterval fromStorage(String? raw) {
    if (raw == null) return AutoCacheCleanInterval.oneWeek;
    return AutoCacheCleanInterval.values.firstWhere(
      (e) => e.name == raw,
      orElse: () => AutoCacheCleanInterval.oneWeek,
    );
  }
}

/// Ringkasan penggunaan cache media terdekripsi lokal, database obrolan, dan Brankas.
class LocalStorageUsageSnapshot {
  final int mediaCacheBytes;
  final int mediaCacheFileCount;
  final Map<MediaCacheCategory, MediaCacheCategoryUsage> categories;
  final int? chatDatabaseBytes;
  final int? vaultBytes;
  final bool showVaultRow;

  const LocalStorageUsageSnapshot({
    required this.mediaCacheBytes,
    required this.mediaCacheFileCount,
    this.categories = const {},
    this.chatDatabaseBytes,
    this.vaultBytes,
    this.showVaultRow = false,
  });

  String get formattedSize => LocalStorageUsageService.formatBytes(mediaCacheBytes);

  /// Daftar kategori tidak kosong, urut mengikuti [MediaCacheCategory.values].
  List<MapEntry<MediaCacheCategory, MediaCacheCategoryUsage>>
  get nonEmptyCategories {
    return MediaCacheCategory.values
        .map((cat) {
          final usage = categories[cat];
          if (usage == null || (usage.fileCount <= 0 && usage.bytes <= 0)) {
            return null;
          }
          return MapEntry(cat, usage);
        })
        .whereType<MapEntry<MediaCacheCategory, MediaCacheCategoryUsage>>()
        .toList();
  }

  /// Jumlah semua baris penyimpanan yang ditampilkan + cache media.
  int get totalStorageBytes =>
      mediaCacheBytes +
      (chatDatabaseBytes ?? 0) +
      (showVaultRow ? (vaultBytes ?? 0) : 0);
}

/// Mengukur dan membersihkan berkas cache media terdekripsi (`decrypted_*`)
/// di direktori temporer perangkat, serta mengukur ukuran SQLCipher DB & Brankas
/// aktif sesuai isolasi sesi (`Master` / `Tamu` / `Duress`).
class LocalStorageUsageService {
  final Future<Directory> Function() _tempDirProvider;
  final Future<String> Function() _databasesDirProvider;
  final Future<Directory> Function() _appDocsDirProvider;
  final Future<bool> Function(String path) _shredFile;
  final String? _userId;

  LocalStorageUsageService({
    Future<Directory> Function()? tempDirProvider,
    Future<String> Function()? databasesDirProvider,
    Future<Directory> Function()? appDocsDirProvider,
    Future<bool> Function(String path)? shredFile,
    String? userId,
  }) : _tempDirProvider = tempDirProvider ?? getTemporaryDirectory,
       _databasesDirProvider = databasesDirProvider ?? getDatabasesPath,
       _appDocsDirProvider =
           appDocsDirProvider ?? getApplicationDocumentsDirectory,
       _shredFile = shredFile ?? AegisShredderService.instance.shredFile,
       _userId = userId;

  static const String decryptedCachePrefix = 'decrypted_';
  static const String _masterDbFileName = 'mekaar_local_messages.db';
  static const String _decoyDbFileName = 'mekaar_decoy.db';
  static const String _vaultFolderName = 'vault_files';
  static const String _autoCleanPrefPrefix = 'mekaar_auto_cache_clean_interval_';
  static const String _lastCleanedPrefPrefix = 'mekaar_cache_last_cleaned_at_';

  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    final kb = bytes / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
    final mb = kb / 1024;
    if (mb < 1024) return '${mb.toStringAsFixed(1)} MB';
    final gb = mb / 1024;
    return '${gb.toStringAsFixed(2)} GB';
  }

  static String _accountSuffix(String? accountId) {
    final clean = accountId?.trim();
    return (clean != null && clean.isNotEmpty) ? clean : 'default';
  }

  static String autoCleanIntervalKey(String? accountId) =>
      '$_autoCleanPrefPrefix${_accountSuffix(accountId)}';

  static String lastCleanedAtKey(String? accountId) =>
      '$_lastCleanedPrefPrefix${_accountSuffix(accountId)}';

  static String formatRelativeCleanedAt(
    DateTime timestamp, {
    DateTime? now,
  }) {
    final ref = now ?? DateTime.now();
    final diff = ref.difference(timestamp);
    if (diff.isNegative || diff.inMinutes < 1) return 'baru saja';
    if (diff.inHours < 1) return '${diff.inMinutes} menit lalu';
    if (diff.inDays < 1) return '${diff.inHours} jam lalu';
    if (diff.inDays < 30) return '${diff.inDays} hari lalu';
    final dd = timestamp.day.toString().padLeft(2, '0');
    final mm = timestamp.month.toString().padLeft(2, '0');
    return '$dd/$mm/${timestamp.year}';
  }

  String _fileNameOf(FileSystemEntity entity) {
    return entity.uri.pathSegments.isNotEmpty
        ? entity.uri.pathSegments.last
        : entity.path.split(Platform.pathSeparator).last;
  }

  bool _isMediaCacheFile(FileSystemEntity entity) {
    if (entity is! File) return false;
    return _fileNameOf(entity).startsWith(decryptedCachePrefix);
  }

  /// Memusnahkan berkas cache lewat AegisShredderService, dengan fallback
  /// aman ke `File.delete()` bila shredder gagal atau berkas masih tersisa.
  Future<bool> _shredOrDeleteFile(File file) async {
    try {
      await _shredFile(file.path);
    } catch (_) {}

    try {
      if (await file.exists()) {
        await file.delete();
      }
      return !(await file.exists());
    } catch (_) {
      return false;
    }
  }

  Future<AutoCacheCleanInterval> loadAutoCleanInterval({
    String? accountId,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return AutoCacheCleanInterval.fromStorage(
        prefs.getString(autoCleanIntervalKey(accountId)),
      );
    } catch (_) {
      return AutoCacheCleanInterval.oneWeek;
    }
  }

  Future<void> saveAutoCleanInterval(
    AutoCacheCleanInterval interval, {
    String? accountId,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(autoCleanIntervalKey(accountId), interval.name);
    } catch (_) {}
  }

  Future<DateTime?> loadLastCleanedAt({String? accountId}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final iso = prefs.getString(lastCleanedAtKey(accountId));
      if (iso == null || iso.isEmpty) return null;
      return DateTime.tryParse(iso);
    } catch (_) {
      return null;
    }
  }

  Future<void> _recordLastCleanedAt({
    String? accountId,
    DateTime? at,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        lastCleanedAtKey(accountId),
        (at ?? DateTime.now()).toIso8601String(),
      );
    } catch (_) {}
  }

  /// Mengukur total dan rincian per kategori media dari berkas `decrypted_*`.
  Future<LocalStorageUsageSnapshot> measureMediaCache() async {
    try {
      final dir = await _tempDirProvider();
      if (!await dir.exists()) {
        return const LocalStorageUsageSnapshot(
          mediaCacheBytes: 0,
          mediaCacheFileCount: 0,
        );
      }

      var totalBytes = 0;
      var fileCount = 0;
      final byteBuckets = <MediaCacheCategory, int>{};
      final countBuckets = <MediaCacheCategory, int>{};

      await for (final entity in dir.list(followLinks: false)) {
        if (!_isMediaCacheFile(entity)) continue;
        try {
          final file = entity as File;
          final len = await file.length();
          final cat = MediaCacheCategory.fromFileName(_fileNameOf(file));
          totalBytes += len;
          fileCount++;
          byteBuckets[cat] = (byteBuckets[cat] ?? 0) + len;
          countBuckets[cat] = (countBuckets[cat] ?? 0) + 1;
        } catch (_) {}
      }

      final categories = <MediaCacheCategory, MediaCacheCategoryUsage>{};
      for (final cat in MediaCacheCategory.values) {
        final count = countBuckets[cat] ?? 0;
        final bytes = byteBuckets[cat] ?? 0;
        if (count > 0 || bytes > 0) {
          categories[cat] = MediaCacheCategoryUsage(
            bytes: bytes,
            fileCount: count,
          );
        }
      }

      return LocalStorageUsageSnapshot(
        mediaCacheBytes: totalBytes,
        mediaCacheFileCount: fileCount,
        categories: categories,
      );
    } catch (_) {
      return const LocalStorageUsageSnapshot(
        mediaCacheBytes: 0,
        mediaCacheFileCount: 0,
      );
    }
  }

  Future<int?> _measureChatDatabaseBytes({required bool isDecoyDatabase}) async {
    try {
      final dbDir = await _databasesDirProvider();
      final dbName = isDecoyDatabase ? _decoyDbFileName : _masterDbFileName;
      final dbFile = File('$dbDir${Platform.pathSeparator}$dbName');
      if (!await dbFile.exists()) return 0;
      return await dbFile.length();
    } catch (_) {
      return null;
    }
  }

  Future<int?> _measureVaultDirectoryBytes(VaultSpace space) async {
    try {
      final appDocDir = await _appDocsDirProvider();
      final effectiveUserId = (_userId != null && _userId.trim().isNotEmpty)
          ? _userId.trim()
          : (SupabaseService.isInitialized
                ? SupabaseService().currentUserId
                : null);
      final safeUid = LocalVaultDatabase.sanitizeUserId(effectiveUserId);
      final vaultDir = Directory(
        safeUid != null
            ? '${appDocDir.path}${Platform.pathSeparator}$_vaultFolderName${Platform.pathSeparator}$safeUid${Platform.pathSeparator}${space.folderName}'
            : '${appDocDir.path}${Platform.pathSeparator}$_vaultFolderName${Platform.pathSeparator}${space.folderName}',
      );
      if (!await vaultDir.exists()) return 0;

      var total = 0;
      await for (final entity in vaultDir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
      return total;
    } catch (_) {
      return null;
    }
  }

  /// Mengukur cache media (per kategori) + ukuran database SQLCipher + Brankas
  /// dengan aturan isolasi sesi ketat:
  /// - Master: Brankas master
  /// - Tamu (`guest`): Brankas decoy saja (tanpa membocorkan master)
  /// - Duress (`isDuressSession == true`): Brankas tidak dibaca & `showVaultRow = false`
  Future<LocalStorageUsageSnapshot> measureStorageOverview({
    required bool isDecoyDatabase,
    required VaultSpace vaultSpace,
    required bool isDuressSession,
  }) async {
    final cache = await measureMediaCache();
    final dbBytes = await _measureChatDatabaseBytes(
      isDecoyDatabase: isDecoyDatabase,
    );
    final showVault = !isDuressSession;
    final vaultBytes = showVault
        ? await _measureVaultDirectoryBytes(vaultSpace)
        : null;

    return LocalStorageUsageSnapshot(
      mediaCacheBytes: cache.mediaCacheBytes,
      mediaCacheFileCount: cache.mediaCacheFileCount,
      categories: cache.categories,
      chatDatabaseBytes: dbBytes,
      vaultBytes: vaultBytes,
      showVaultRow: showVault,
    );
  }

  /// Membersihkan seluruh cache `decrypted_*` via shredder (Item 4) secara *fail-closed*:
  /// - Bila shredder melempar error, tetap mencoba fallback `File.delete()`.
  /// - Bila *list* direktori gagal atau berkas gagal dihapus/masih ada, tidak
  ///   mencatat `lastCleanedAt` dan melempar `StateError('CACHE_WIPE_INCOMPLETE: ...')`.
  Future<int> clearMediaCache({
    String? accountId,
    DateTime? now,
  }) async {
    var deletedCount = 0;
    final failedPaths = <String>[];
    try {
      Directory? dir;
      try {
        dir = await _tempDirProvider();
      } on MissingPluginException catch (_) {
        dir = null;
      } catch (e) {
        failedPaths.add('dir:$e');
      }
      if (dir != null) {
        try {
          if (await dir.exists()) {
            await for (final entity in dir.list(followLinks: false)) {
              if (!_isMediaCacheFile(entity)) continue;
              final file = entity as File;
              if (await _shredOrDeleteFile(file)) {
                deletedCount++;
              } else {
                failedPaths.add(file.path);
              }
            }
          }
        } catch (e) {
          failedPaths.add('dir:$e');
        }
      }
    } finally {
      clearDecryptedMediaMemoryCache();
    }

    if (failedPaths.isNotEmpty) {
      throw StateError('CACHE_WIPE_INCOMPLETE: ${failedPaths.join(', ')}');
    }

    await _recordLastCleanedAt(accountId: accountId, at: now);
    return deletedCount;
  }

  /// Mengekstrak `<messageId>` dari nama berkas cache `decrypted_<messageId>.<ext>`
  /// (atau `decrypted_<messageId>` tanpa ekstensi). Mengembalikan `null` bila bukan
  /// berkas cache `decrypted_`.
  static String? extractMessageIdFromCacheFileName(String fileName) {
    if (!fileName.startsWith(decryptedCachePrefix)) return null;
    final rest = fileName.substring(decryptedCachePrefix.length);
    if (rest.isEmpty) return null;
    final dotIndex = rest.lastIndexOf('.');
    if (dotIndex <= 0) return rest;
    return rest.substring(0, dotIndex);
  }

  static String _sanitizeVideoId(String raw) =>
      raw.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');

  static final RegExp _videoPlaybackRegex = RegExp(
    r'^(reg|vo|vault|play)_(.+)_([0-9a-fA-F-]{36})\.mp4$',
  );

  /// Membersihkan berkas cache `decrypted_<messageId>.*`, `mekaar_video_cache/<id>.aegis`,
  /// dan `mekaar_video_playback/{reg,vo,vault,play}_<id>_<uuid>.mp4` secara tersaring
  /// dan ketat untuk Reset Sesi:
  /// - [protectedMessageIds] selalu menang atas [targetMessageIds].
  /// - Cache tak terpetakan dihapus HANYA bila [deleteUnmappedCache] bernilai `true`.
  /// - Kegagalan hapus atau list direktori melempar [StateError]/exception.
  Future<int> purgeScopedDecryptedMedia({
    required Set<String> targetMessageIds,
    required Set<String> protectedMessageIds,
    required bool deleteUnmappedCache,
    String? accountId,
    DateTime? now,
  }) async {
    final sanitizedTargetIds =
        targetMessageIds.map(_sanitizeVideoId).toSet();
    final sanitizedProtectedIds =
        protectedMessageIds.map(_sanitizeVideoId).toSet();

    bool shouldDeleteRawId(String? msgId) {
      if (msgId != null && protectedMessageIds.contains(msgId)) return false;
      if (msgId != null && targetMessageIds.contains(msgId)) return true;
      return deleteUnmappedCache;
    }

    bool shouldDeleteSanitizedId(String? safeId) {
      if (safeId != null && sanitizedProtectedIds.contains(safeId)) {
        return false;
      }
      if (safeId != null && sanitizedTargetIds.contains(safeId)) return true;
      return deleteUnmappedCache;
    }

    var deletedCount = 0;
    try {
      final dir = await _tempDirProvider();
      if (await dir.exists()) {
        await for (final entity in dir.list(followLinks: false)) {
          if (!_isMediaCacheFile(entity)) continue;
          final msgId = extractMessageIdFromCacheFileName(_fileNameOf(entity));
          if (!shouldDeleteRawId(msgId)) continue;
          if (!await _shredOrDeleteFile(entity as File)) {
            throw StateError(
              'Gagal memusnahkan berkas cache media: ${entity.path}',
            );
          }
          deletedCount++;
        }

        final videoCacheDir = Directory(
          '${dir.path}${Platform.pathSeparator}mekaar_video_cache',
        );
        if (await videoCacheDir.exists()) {
          await for (final entity in videoCacheDir.list(followLinks: false)) {
            if (entity is! File) continue;
            final name = _fileNameOf(entity);
            if (!name.endsWith('.aegis')) continue;
            final safeId = name.substring(0, name.length - '.aegis'.length);
            if (!shouldDeleteSanitizedId(safeId.isEmpty ? null : safeId)) {
              continue;
            }
            if (!await _shredOrDeleteFile(entity)) {
              throw StateError(
                'Gagal memusnahkan berkas cache video: ${entity.path}',
              );
            }
            deletedCount++;
          }
        }

        final videoPlaybackDir = Directory(
          '${dir.path}${Platform.pathSeparator}mekaar_video_playback',
        );
        if (await videoPlaybackDir.exists()) {
          await for (final entity
              in videoPlaybackDir.list(followLinks: false)) {
            if (entity is! File) continue;
            final name = _fileNameOf(entity);
            final match = _videoPlaybackRegex.firstMatch(name);
            final safeId = match?.group(2);
            if (!shouldDeleteSanitizedId(safeId)) continue;
            if (!await _shredOrDeleteFile(entity)) {
              throw StateError(
                'Gagal memusnahkan berkas putar video: ${entity.path}',
              );
            }
            deletedCount++;
          }
        }
      }
    } finally {
      clearDecryptedMediaMemoryCache();
    }

    if (deletedCount > 0) {
      await _recordLastCleanedAt(accountId: accountId, at: now);
    }
    return deletedCount;
  }

  /// Menjalankan pembersihan otomatis untuk berkas `decrypted_*` yang melewati
  /// ambang umur [interval]. Tidak menyentuh database maupun Brankas.
  Future<int> runAutoCleanIfNeeded({
    required AutoCacheCleanInterval interval,
    String? accountId,
    DateTime? now,
  }) async {
    if (interval == AutoCacheCleanInterval.never) return 0;

    final refNow = now ?? DateTime.now();
    final cutoff = refNow.subtract(Duration(days: interval.days));
    var deletedCount = 0;

    try {
      final dir = await _tempDirProvider();
      if (await dir.exists()) {
        await for (final entity in dir.list(followLinks: false)) {
          if (!_isMediaCacheFile(entity)) continue;
          try {
            final file = entity as File;
            final stat = await file.stat();
            if (stat.modified.isBefore(cutoff)) {
              if (await _shredOrDeleteFile(file)) {
                deletedCount++;
              }
            }
          } catch (_) {}
        }
      }
    } catch (_) {}

    if (deletedCount > 0) {
      clearDecryptedMediaMemoryCache();
      await _recordLastCleanedAt(accountId: accountId, at: refNow);
    }
    return deletedCount;
  }
}
