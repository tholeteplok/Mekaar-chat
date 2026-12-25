import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import '../../core/services/opt_in_diagnostics_service.dart';
import '../../core/constants/media_attachment_limits.dart';
import '../../src/rust/api/protocol_v2_api.dart' as rust_v2;
import 'aegis_memory_guard_service.dart';
import 'aegis_shredder_service.dart';
import 'e2ee_service.dart';
import 'supabase_service.dart';

/// Hasil enkripsi & unggah media streaming `MKST` v2 (Protokol v2 Fase 4C).
class MkstV2MediaUploadResult {
  final String url;
  final String objectName;
  final String keyB64;
  final String ciphertextHashB64;
  final int origSize;
  final int paddedPlaintextSize;
  final int wireSize;
  final String cipherFormat;

  const MkstV2MediaUploadResult({
    required this.url,
    required this.objectName,
    required this.keyB64,
    required this.ciphertextHashB64,
    required this.origSize,
    required this.paddedPlaintextSize,
    required this.wireSize,
    this.cipherFormat = 'mkst-v2',
  });
}

/// Kontrak kripto streaming `MKST` v2 agar dapat diuji tanpa DLL native.
abstract class MkstV2NativeCrypto {
  Future<({
    List<int> ciphertextHash,
    int origSize,
    int paddedPlaintextSize,
    int wireSize,
  })> encryptFile({
    required String inputPath,
    required String outputPath,
    required List<int> key,
  });

  Future<int> decryptFile({
    required String inputPath,
    required String outputPath,
    required List<int> key,
    required List<int> expectedCiphertextHash,
  });
}

class FrbMkstV2NativeCrypto implements MkstV2NativeCrypto {
  @override
  Future<({
    List<int> ciphertextHash,
    int origSize,
    int paddedPlaintextSize,
    int wireSize,
  })> encryptFile({
    required String inputPath,
    required String outputPath,
    required List<int> key,
  }) async {
    await AegisShredderService.ensureInitialized();
    final slotId = await AegisMemoryGuardService.instance.storeKey(key);
    try {
      final dto = await rust_v2.v2EncryptFileMkstV2(
        inputPath: inputPath,
        outputPath: outputPath,
        keySlotId: slotId,
      );
      return (
        ciphertextHash: dto.ciphertextHash,
        origSize: dto.origSize.toInt(),
        paddedPlaintextSize: dto.paddedPlaintextSize.toInt(),
        wireSize: dto.wireSize.toInt(),
      );
    } finally {
      await AegisMemoryGuardService.instance.zeroizeKey(slotId);
    }
  }

  @override
  Future<int> decryptFile({
    required String inputPath,
    required String outputPath,
    required List<int> key,
    required List<int> expectedCiphertextHash,
  }) async {
    await AegisShredderService.ensureInitialized();
    final slotId = await AegisMemoryGuardService.instance.storeKey(key);
    try {
      final len = await rust_v2.v2DecryptFileMkstV2(
        inputPath: inputPath,
        outputPath: outputPath,
        keySlotId: slotId,
        expectedCiphertextHash: expectedCiphertextHash,
      );
      return len.toInt();
    } finally {
      await AegisMemoryGuardService.instance.zeroizeKey(slotId);
    }
  }
}

/// Exception dilempar saat pengguna membatalkan unggahan media yang sedang berjalan (C4).
class MediaUploadCancelledException implements Exception {
  final String message;

  const MediaUploadCancelledException([
    this.message = 'Pengunggahan media dibatalkan.',
  ]);

  @override
  String toString() => message;
}

/// Token pembatalan unggahan media yang dapat menghentikan transfer jaringan secara seketika (C4).
class MediaUploadCancelToken {
  bool _isCancelled = false;
  VoidCallback? _onAbort;

  bool get isCancelled => _isCancelled;

  /// Mendaftarkan callback pembatalan level transport (mis. `HttpClient.close(force: true)`).
  void registerAbort(VoidCallback onAbort) {
    if (_isCancelled) {
      onAbort();
      return;
    }
    _onAbort = onAbort;
  }

  /// Membatalkan unggahan dan menutup koneksi aktif bila sudah berjalan.
  void cancel() {
    if (_isCancelled) return;
    _isCancelled = true;
    final abort = _onAbort;
    _onAbort = null;
    abort?.call();
  }
}

/// Service for uploading chat media to Supabase Storage.
/// Bucket name: 'chat-media' — must be created in Supabase dashboard (or via migration).
class MediaUploadService {
  final SupabaseClient _client;

  static const String chatMediaBucket = 'chat-media';

  /// Batas ukuran maksimal berkas keras di bucket Supabase Storage: 15 MB
  /// (untuk foto/dokumen batch, validator UI memakai batas ketat 10 MB/file & 20 MB/batch).
  static const int maxFileSizeBytes =
      MediaAttachmentLimits.serverBucketHardLimitBytes;

  MediaUploadService(this._client);

  /// Uploads and encrypts [file] before storing it in Supabase Storage.
  /// Menghapus jejak metadata (roomId, userId, timestamp, dan ekstensi file)
  /// dengan menggunakan identifier acak 'blobs/{uuid}.bin'.
  /// Mendukung pembatalan di tengah transfer melalui [cancelToken] (C4).
  Future<({String url, String keyB64})> uploadEncryptedChatMedia(
    File file,
    String roomId, {
    MediaUploadCancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled == true) {
      throw const MediaUploadCancelledException();
    }

    final sw = Stopwatch()..start();
    var byteSize = 0;
    try {
      final length = await file.length();
      byteSize = length;
      if (length > maxFileSizeBytes) {
        throw Exception('Ukuran berkas melebihi batas maksimal 15 MB.');
      }

      // Anonimisasi storage path: tidak memuat roomId, userId, timestamp, atau ekstensi asli
      final randomBlobId = const Uuid().v4();
      final storagePath = 'blobs/$randomBlobId.bin';

      // Baca byte asli file, lalu enkripsi & padding menggunakan E2EE
      final rawBytes = await file.readAsBytes();
      if (cancelToken?.isCancelled == true) {
        throw const MediaUploadCancelledException();
      }
      final encryptedResult = await E2eeService.instance.encryptMedia(rawBytes);
      if (cancelToken?.isCancelled == true) {
        throw const MediaUploadCancelledException();
      }

      if (cancelToken != null) {
        await _uploadBytesAbortable(
          storagePath: storagePath,
          bytes: encryptedResult.bytes,
          cancelToken: cancelToken,
        );
      } else {
        await _client.storage.from('chat-media').uploadBinary(
          storagePath,
          encryptedResult.bytes,
          fileOptions: const FileOptions(
            contentType: 'application/octet-stream',
            upsert: false,
          ),
        );
      }

      final publicUrl = _client.storage.from('chat-media').getPublicUrl(storagePath);
      if (cancelToken?.isCancelled == true) {
        await deleteMediaByUrl(publicUrl);
        throw const MediaUploadCancelledException();
      }
      OptInDiagnosticsService.instance.chatCollector.recordMediaTransfer(
        isUpload: true,
        success: true,
        byteSize: byteSize,
        durationMs: sw.elapsedMilliseconds,
        isExcludedRoom: OptInDiagnosticsService.instance.isRoomExcluded(roomId),
      );
      return (url: publicUrl, keyB64: encryptedResult.keyB64);
    } catch (e) {
      if (e is! MediaUploadCancelledException) {
        OptInDiagnosticsService.instance.chatCollector.recordMediaTransfer(
          isUpload: true,
          success: false,
          byteSize: byteSize,
          durationMs: sw.elapsedMilliseconds,
          isExcludedRoom: OptInDiagnosticsService.instance.isRoomExcluded(roomId),
        );
      }
      rethrow;
    }
  }

  /// Mengenkripsi [file] secara streaming (`MKST` v2, padding blok 16 KiB,
  /// SHA-256 *streaming* atas ciphertext) tanpa memuat seluruh berkas ke RAM,
  /// lalu mengunggah ke path anonim `blobs/{uuid}.bin` (kompatibel Migrasi
  /// 123/124/128/152) dan selalu menghancurkan berkas sementara.
  Future<MkstV2MediaUploadResult> uploadEncryptedChatMediaMkstV2(
    File file,
    String roomId, {
    MediaUploadCancelToken? cancelToken,
    MkstV2NativeCrypto? cryptoOverride,
  }) async {
    if (cancelToken?.isCancelled == true) {
      throw const MediaUploadCancelledException();
    }

    final length = await file.length();
    if (length > maxFileSizeBytes) {
      throw Exception('Ukuran berkas melebihi batas maksimal 15 MB.');
    }

    final randomBlobId = const Uuid().v4();
    final storagePath = 'blobs/$randomBlobId.bin';
    final random = Random.secure();
    final key = List<int>.generate(32, (_) => random.nextInt(256));
    final tempFile = File(
      '${Directory.systemTemp.path}/mkst_v2_$randomBlobId.enc',
    );
    final crypto = cryptoOverride ?? FrbMkstV2NativeCrypto();

    try {
      final enc = await crypto.encryptFile(
        inputPath: file.path,
        outputPath: tempFile.path,
        key: key,
      );
      if (cancelToken?.isCancelled == true) {
        throw const MediaUploadCancelledException();
      }

      if (cancelToken != null) {
        final ctBytes = await tempFile.readAsBytes();
        await _uploadBytesAbortable(
          storagePath: storagePath,
          bytes: ctBytes,
          cancelToken: cancelToken,
        );
      } else {
        await _client.storage.from(chatMediaBucket).upload(
              storagePath,
              tempFile,
              fileOptions: const FileOptions(
                contentType: 'application/octet-stream',
                upsert: false,
              ),
            );
      }

      final publicUrl =
          _client.storage.from(chatMediaBucket).getPublicUrl(storagePath);
      if (cancelToken?.isCancelled == true) {
        await deleteMediaByUrl(publicUrl);
        throw const MediaUploadCancelledException();
      }

      OptInDiagnosticsService.instance.chatCollector.recordMediaTransfer(
        isUpload: true,
        success: true,
        byteSize: length,
        durationMs: 0,
        isExcludedRoom: OptInDiagnosticsService.instance.isRoomExcluded(roomId),
      );
      return MkstV2MediaUploadResult(
        url: publicUrl,
        objectName: storagePath,
        keyB64: base64Encode(key),
        ciphertextHashB64: base64Encode(enc.ciphertextHash),
        origSize: enc.origSize,
        paddedPlaintextSize: enc.paddedPlaintextSize,
        wireSize: enc.wireSize,
      );
    } catch (e) {
      if (e is! MediaUploadCancelledException) {
        OptInDiagnosticsService.instance.chatCollector.recordMediaTransfer(
          isUpload: true,
          success: false,
          byteSize: length,
          durationMs: 0,
          isExcludedRoom: OptInDiagnosticsService.instance.isRoomExcluded(roomId),
        );
      }
      rethrow;
    } finally {
      if (await tempFile.exists()) {
        try {
          await AegisShredderService.instance.shredFile(tempFile.path);
        } catch (_) {
          try {
            await tempFile.delete();
          } catch (_) {}
        }
      }
    }
  }

  /// Mendekripsi berkas media `MKST` v2 secara streaming & *fail-closed*.
  static Future<int> decryptDownloadedMediaMkstV2({
    required File encryptedFile,
    required File outputFile,
    required String keyB64,
    required String expectedCiphertextHashB64,
    MkstV2NativeCrypto? cryptoOverride,
  }) async {
    final key = base64Decode(keyB64);
    if (key.length != 32) {
      throw ArgumentError('Panjang media key MKST v2 wajib 32 byte');
    }
    final hash = base64Decode(expectedCiphertextHashB64);
    if (hash.length != 32) {
      throw ArgumentError('Panjang ciphertext_hash MKST v2 wajib 32 byte');
    }
    final crypto = cryptoOverride ?? FrbMkstV2NativeCrypto();
    return crypto.decryptFile(
      inputPath: encryptedFile.path,
      outputPath: outputFile.path,
      key: key,
      expectedCiphertextHash: hash,
    );
  }

  @visibleForTesting
  Future<Map<String, String>> resolveAbortableUploadHeaders() async {
    final headers = Map<String, String>.from(_client.storage.headers);

    var apiKey = headers['apikey'] ?? headers['Apikey'];
    if (apiKey == null || apiKey.trim().isEmpty) {
      try {
        apiKey = _client.auth.headers['apikey'];
      } catch (_) {}
    }

    String? accessToken;
    try {
      final session = _client.auth.currentSession;
      if (session != null) {
        if (session.isExpired) {
          try {
            final refreshed = await _client.auth.refreshSession();
            accessToken = refreshed.session?.accessToken ?? session.accessToken;
          } catch (_) {
            accessToken = session.accessToken;
          }
        } else {
          accessToken = session.accessToken;
        }
      }
    } catch (_) {}

    if (apiKey != null && apiKey.trim().isNotEmpty) {
      headers.putIfAbsent('apikey', () => apiKey!.trim());
    }

    final hasAuthorization = headers.keys.any(
      (k) =>
          k.toLowerCase() == 'authorization' &&
          (headers[k]?.trim().isNotEmpty ?? false),
    );
    if (!hasAuthorization) {
      final bearerToken =
          (accessToken != null && accessToken.trim().isNotEmpty)
          ? accessToken.trim()
          : apiKey?.trim();
      if (bearerToken != null && bearerToken.isNotEmpty) {
        headers['Authorization'] = 'Bearer $bearerToken';
      }
    }

    headers[HttpHeaders.contentTypeHeader] = 'application/octet-stream';
    headers['x-upsert'] = 'false';
    headers.putIfAbsent('cache-control', () => '3600');
    return headers;
  }

  Future<void> _uploadBytesAbortable({
    required String storagePath,
    required Uint8List bytes,
    required MediaUploadCancelToken cancelToken,
  }) async {
    final uploadHeaders = await resolveAbortableUploadHeaders();
    if (cancelToken.isCancelled) {
      throw const MediaUploadCancelledException();
    }

    final baseUrl = _client.storage.url.replaceAll(RegExp(r'/+$'), '');
    final uri = Uri.parse('$baseUrl/object/$chatMediaBucket/$storagePath');
    final httpClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30);

    cancelToken.registerAbort(() {
      try {
        httpClient.close(force: true);
      } catch (_) {}
    });

    try {
      final request = await httpClient.postUrl(uri);
      uploadHeaders.forEach((key, value) {
        request.headers.set(key, value);
      });
      request.contentLength = bytes.length;

      const chunkSize = 32768;
      for (var offset = 0; offset < bytes.length; offset += chunkSize) {
        if (cancelToken.isCancelled) {
          throw const MediaUploadCancelledException();
        }
        final end = (offset + chunkSize < bytes.length)
            ? offset + chunkSize
            : bytes.length;
        request.add(bytes.sublist(offset, end));
        await request.flush();
      }

      if (cancelToken.isCancelled) {
        throw const MediaUploadCancelledException();
      }

      final response = await request.close();
      if (cancelToken.isCancelled) {
        throw const MediaUploadCancelledException();
      }
      final body = await utf8.decodeStream(response);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw Exception(
          'Gagal mengunggah media (${response.statusCode}): $body',
        );
      }
    } catch (e) {
      if (cancelToken.isCancelled || e is MediaUploadCancelledException) {
        throw const MediaUploadCancelledException();
      }
      rethrow;
    } finally {
      try {
        httpClient.close(force: false);
      } catch (_) {}
    }
  }

  /// Returns a signed URL valid for 7 days (for private buckets).
  Future<String> getSignedUrl(
    String storagePath, {
    int expiresInSeconds = 604800,
  }) async {
    return await _client.storage
        .from(chatMediaBucket)
        .createSignedUrl(storagePath, expiresInSeconds);
  }

  /// Mengekstrak path objek relatif di bucket `chat-media` dari URL publik,
  /// signed URL, atau URL authenticated storage. Mengembalikan `null` bila URL
  /// bukan berasal dari bucket `chat-media`.
  static String? extractChatMediaStoragePath(String url) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return null;
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    final bucketIdx = segments.indexOf(chatMediaBucket);
    if (bucketIdx == -1 || bucketIdx >= segments.length - 1) {
      return null;
    }
    final storagePath = segments.sublist(bucketIdx + 1).join('/');
    return storagePath.isEmpty ? null : storagePath;
  }

  /// Mengunduh byte media secara terautentikasi via SDK Supabase Storage bila
  /// URL menunjuk bucket `chat-media` (aman untuk bucket private maupun public),
  /// dengan fallback `HttpClient` untuk URL eksternal lain.
  static Future<Uint8List?> downloadChatMediaBytes(
    String url, {
    SupabaseClient? client,
    Duration timeout = const Duration(seconds: 45),
    String? roomId,
    bool excludeDiagnostics = false,
  }) async {
    final sw = Stopwatch()..start();
    bool isExcluded() =>
        excludeDiagnostics ||
        OptInDiagnosticsService.instance.isRoomExcluded(roomId);

    try {
      final storagePath = extractChatMediaStoragePath(url);
      if (storagePath != null) {
        final effectiveClient =
            client ?? (SupabaseService.isInitialized ? Supabase.instance.client : null);
        if (effectiveClient != null) {
          final bytes = await effectiveClient.storage
              .from(chatMediaBucket)
              .download(storagePath)
              .timeout(timeout);
          OptInDiagnosticsService.instance.chatCollector.recordMediaTransfer(
            isUpload: false,
            success: bytes.isNotEmpty,
            byteSize: bytes.length,
            durationMs: sw.elapsedMilliseconds,
            isExcludedRoom: isExcluded(),
          );
          return bytes;
        }
      }

      final uri = Uri.tryParse(url.trim());
      if (uri == null || !uri.hasScheme) {
        OptInDiagnosticsService.instance.chatCollector.recordMediaTransfer(
          isUpload: false,
          success: false,
          byteSize: 0,
          durationMs: sw.elapsedMilliseconds,
          isExcludedRoom: isExcluded(),
        );
        return null;
      }

      final httpClient = HttpClient()
        ..connectionTimeout = const Duration(seconds: 30);
      try {
        final request = await httpClient.getUrl(uri);
        final response = await request.close().timeout(timeout);
        if (response.statusCode != 200) {
          OptInDiagnosticsService.instance.chatCollector.recordMediaTransfer(
            isUpload: false,
            success: false,
            byteSize: 0,
            durationMs: sw.elapsedMilliseconds,
            isExcludedRoom: isExcluded(),
          );
          return null;
        }
        final chunks = await response.fold<List<int>>([], (a, b) => a..addAll(b));
        final result = Uint8List.fromList(chunks);
        OptInDiagnosticsService.instance.chatCollector.recordMediaTransfer(
          isUpload: false,
          success: result.isNotEmpty,
          byteSize: result.length,
          durationMs: sw.elapsedMilliseconds,
          isExcludedRoom: isExcluded(),
        );
        return result;
      } finally {
        httpClient.close(force: false);
      }
    } catch (_) {
      OptInDiagnosticsService.instance.chatCollector.recordMediaTransfer(
        isUpload: false,
        success: false,
        byteSize: 0,
        durationMs: sw.elapsedMilliseconds,
        isExcludedRoom: isExcluded(),
      );
      rethrow;
    }
  }

  /// Deletes a file from chat-media bucket by its public URL.
  Future<void> deleteMediaByUrl(String publicUrl) async {
    try {
      final uri = Uri.parse(publicUrl);
      final pathSegments = uri.pathSegments;
      final bucketIdx = pathSegments.indexOf('chat-media');
      if (bucketIdx != -1 && bucketIdx < pathSegments.length - 1) {
        final storagePath = pathSegments.sublist(bucketIdx + 1).join('/');
        await _client.storage.from('chat-media').remove([storagePath]);
      }
    } catch (e) {
      // Log: file orphan di storage jika deletion gagal
      debugPrint('[MediaUploadService] deleteMediaByUrl gagal: $e');
    }
  }
}
