import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import '../../core/widgets/video/mekaar_video_player_controller.dart';
import 'aegis_memory_guard_service.dart';
import 'aegis_shredder_service.dart';
import 'aegis_stream_cipher_service.dart';

/// Jenis pemicu penghentian paksa pemutaran video internal.
enum VideoInterruptionReason {
  incomingCall,
  sosActive,
  appLocked,
  burnOnExit,
}

@immutable
class VideoInterruptionEvent {
  final VideoInterruptionReason reason;
  final String? roomId;

  const VideoInterruptionEvent(this.reason, {this.roomId});
}

/// Mengelola siklus hidup berkas video plaintext dan cache terenkripsi di sandbox aplikasi.
///
/// Aturan terkunci:
/// - Hanya beroperasi di sub-direktori sandbox aplikasi (`tempDir`), tidak pernah
///   menyalin ke penyimpanan bersama atau galeri.
/// - `regular`: dapat di-cache **terenkripsi** (`.aegis`) memakai `AegisStreamCipherService`,
///   didekripsi sementara hanya selama diputar, plaintext di-shred saat pemutar ditutup,
///   dan cache terenkripsi disapu saat kunci/logout/burn-on-exit.
/// - `viewOnce` & `vault`: tidak pernah di-cache; plaintext selalu di-shred saat pemutar ditutup.
class VideoPlaybackLifecycleService {
  VideoPlaybackLifecycleService._();
  static final VideoPlaybackLifecycleService instance =
      VideoPlaybackLifecycleService._();

  @visibleForTesting
  VideoPlaybackLifecycleService.forTesting({
    Future<Directory> Function()? tempDirProvider,
    Future<bool> Function(String path)? shredFile,
  })  : _tempDirProviderOverride = tempDirProvider,
        _shredFileOverride = shredFile;

  static const String cacheSubdirName = 'mekaar_video_cache';
  static const String playbackSubdirName = 'mekaar_video_playback';

  Future<Directory> Function()? _tempDirProviderOverride;
  Future<bool> Function(String path)? _shredFileOverride;

  final Map<String, String?> _activePlaybackRoomByPath = <String, String?>{};
  final Map<String, String?> _cachedRoomByMediaId = <String, String?>{};
  final StreamController<VideoInterruptionEvent> _interruptionController =
      StreamController<VideoInterruptionEvent>.broadcast();

  BigInt? _cacheKeySlotId;

  Stream<VideoInterruptionEvent> get interruptionStream =>
      _interruptionController.stream;

  void notifyInterruption(VideoInterruptionReason reason, {String? roomId}) {
    if (!_interruptionController.isClosed) {
      _interruptionController.add(
        VideoInterruptionEvent(reason, roomId: roomId),
      );
    }
  }

  Future<Directory> _resolveTempDir() async {
    final override = _tempDirProviderOverride;
    return override != null ? await override() : await getTemporaryDirectory();
  }

  Future<Directory> getCacheDir() async {
    final root = await _resolveTempDir();
    final dir = Directory('${root.path}${Platform.pathSeparator}$cacheSubdirName');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<Directory> getPlaybackDir() async {
    final root = await _resolveTempDir();
    final dir = Directory('${root.path}${Platform.pathSeparator}$playbackSubdirName');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  String _sanitizeId(String raw) =>
      raw.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');

  Future<BigInt> _ensureCacheKeySlot() async {
    final existing = _cacheKeySlotId;
    if (existing != null &&
        await AegisMemoryGuardService.instance.hasKey(existing)) {
      return existing;
    }
    final rng = Random.secure();
    final rawKey = List<int>.generate(32, (_) => rng.nextInt(256));
    final slotId = await AegisMemoryGuardService.instance.storeKey(rawKey);
    for (var i = 0; i < rawKey.length; i++) {
      rawKey[i] = 0;
    }
    _cacheKeySlotId = slotId;
    return slotId;
  }

  Future<void> _shredPath(String path) async {
    if (path.isEmpty) return;
    final shredFn = _shredFileOverride ?? AegisShredderService.instance.shredFile;
    try {
      await shredFn(path);
    } catch (_) {}
    final f = File(path);
    if (await f.exists()) {
      try {
        await f.delete();
      } catch (_) {}
    }
  }

  /// Mencoba mendekripsi cache terenkripsi milik video [mediaId] ke berkas putar
  /// sementara di sandbox `mekaar_video_playback/`. Mengembalikan `null` jika
  /// tidak ada cache atau kunci sesi sudah di-zeroize.
  Future<File?> tryDecryptCachedRegular({
    required String mediaId,
    String? roomId,
  }) async {
    final slotId = _cacheKeySlotId;
    if (slotId == null ||
        !(await AegisMemoryGuardService.instance.hasKey(slotId))) {
      return null;
    }
    final safeId = _sanitizeId(mediaId);
    final cacheDir = await getCacheDir();
    final encFile = File(
      '${cacheDir.path}${Platform.pathSeparator}$safeId.aegis',
    );
    if (!await encFile.exists() || await encFile.length() == 0) {
      return null;
    }

    final playDir = await getPlaybackDir();
    final token = const Uuid().v4();
    final tmpPath =
        '${playDir.path}${Platform.pathSeparator}play_${safeId}_$token.mp4';
    try {
      await AegisStreamCipherService.instance.decryptFileStream(
        srcPath: encFile.path,
        dstPath: tmpPath,
        keySlotId: slotId,
      );
      final out = File(tmpPath);
      if (await out.exists() && await out.length() > 0) {
        _activePlaybackRoomByPath[out.path] = roomId;
        return out;
      }
      await _shredPath(tmpPath);
      return null;
    } catch (_) {
      await _shredPath(tmpPath);
      return null;
    }
  }

  /// Mempersiapkan berkas putar plaintext sementara di sandbox `mekaar_video_playback/`.
  ///
  /// Untuk [VideoPlaybackKind.regular], salinan terenkripsi disimpan ke `mekaar_video_cache/`
  /// dan [sourceFile] dibersihkan bila berada di luar `mekaar_video_playback/`.
  /// Untuk [VideoPlaybackKind.viewOnce], tidak pernah menulis ke `mekaar_video_cache/`.
  Future<File> preparePlayableFile({
    required String mediaId,
    required File sourceFile,
    required VideoPlaybackKind kind,
    String? roomId,
    bool shredSourceIfCopied = true,
  }) async {
    final safeId = _sanitizeId(mediaId);
    final playDir = await getPlaybackDir();
    final token = const Uuid().v4();
    final prefix = switch (kind) {
      VideoPlaybackKind.regular => 'reg',
      VideoPlaybackKind.viewOnce => 'vo',
      VideoPlaybackKind.vault => 'vault',
    };
    final playPath =
        '${playDir.path}${Platform.pathSeparator}${prefix}_${safeId}_$token.mp4';

    if (kind == VideoPlaybackKind.regular) {
      final cacheDir = await getCacheDir();
      final encPath =
          '${cacheDir.path}${Platform.pathSeparator}$safeId.aegis';
      final slotId = await _ensureCacheKeySlot();
      await AegisStreamCipherService.instance.encryptFileStream(
        srcPath: sourceFile.path,
        dstPath: encPath,
        keySlotId: slotId,
      );
      _cachedRoomByMediaId[safeId] = roomId;
    }

    final copied = await sourceFile.copy(playPath);
    _activePlaybackRoomByPath[copied.path] = roomId;

    if (shredSourceIfCopied &&
        sourceFile.absolute.path != copied.absolute.path) {
      await _shredPath(sourceFile.path);
    }
    return copied;
  }

  /// Dipanggil tepat saat pemutar video ditutup: selalu men-shred berkas putar plaintext.
  Future<void> onPlayerClosed({
    required File playbackFile,
    required VideoPlaybackKind kind,
  }) async {
    _activePlaybackRoomByPath.remove(playbackFile.path);
    await _shredPath(playbackFile.path);
  }

  /// Menyapu seluruh berkas plaintext yatim di `mekaar_video_playback/` serta
  /// berkas `.aegis` yatim dari sesi lama di `mekaar_video_cache/` (mis. pasca crash/kill).
  Future<int> sweepOrphanedPlaybackFiles() async {
    var count = 0;
    final playDir = await getPlaybackDir();
    if (await playDir.exists()) {
      await for (final entity in playDir.list(followLinks: false)) {
        if (entity is File) {
          _activePlaybackRoomByPath.remove(entity.path);
          await _shredPath(entity.path);
          count++;
        }
      }
    }

    final cacheDir = await getCacheDir();
    if (await cacheDir.exists()) {
      final hasActiveKey =
          _cacheKeySlotId != null &&
          await AegisMemoryGuardService.instance.hasKey(_cacheKeySlotId!);
      await for (final entity in cacheDir.list(followLinks: false)) {
        if (entity is File) {
          final fileName = entity.uri.pathSegments.isNotEmpty
              ? entity.uri.pathSegments.last
              : entity.path;
          if (!fileName.endsWith('.aegis')) continue;
          final mediaId = fileName.substring(
            0,
            fileName.length - '.aegis'.length,
          );
          if (!hasActiveKey || !_cachedRoomByMediaId.containsKey(mediaId)) {
            await _shredPath(entity.path);
            count++;
          }
        }
      }
    }
    return count;
  }

  /// Menyapu seluruh berkas putar & cache video terenkripsi untuk [roomId] (Burn-on-Exit).
  Future<int> sweepRoomCaches(String roomId) async {
    var count = 0;
    final matchingPlayPaths = _activePlaybackRoomByPath.entries
        .where((e) => e.value == roomId)
        .map((e) => e.key)
        .toList();
    for (final p in matchingPlayPaths) {
      _activePlaybackRoomByPath.remove(p);
      await _shredPath(p);
      count++;
    }

    final cacheDir = await getCacheDir();
    final matchingIds = _cachedRoomByMediaId.entries
        .where((e) => e.value == roomId)
        .map((e) => e.key)
        .toList();
    for (final safeId in matchingIds) {
      _cachedRoomByMediaId.remove(safeId);
      final encPath =
          '${cacheDir.path}${Platform.pathSeparator}$safeId.aegis';
      await _shredPath(encPath);
      count++;
    }
    notifyInterruption(VideoInterruptionReason.burnOnExit, roomId: roomId);
    return count;
  }

  /// Menyapu seluruh berkas di `mekaar_video_playback/` & `mekaar_video_cache/` serta
  /// me-zeroize kunci cache di RAM (dipanggil saat Auto-Lock, Logout, dan Hapus Akun).
  Future<int> sweepAllVideoCaches() async {
    var count = await sweepOrphanedPlaybackFiles();

    final cacheDir = await getCacheDir();
    if (await cacheDir.exists()) {
      await for (final entity in cacheDir.list(followLinks: false)) {
        if (entity is File) {
          await _shredPath(entity.path);
          count++;
        }
      }
    }
    _cachedRoomByMediaId.clear();

    final slotId = _cacheKeySlotId;
    _cacheKeySlotId = null;
    if (slotId != null) {
      try {
        await AegisMemoryGuardService.instance.zeroizeKey(slotId);
      } catch (_) {}
    }
    return count;
  }
}
