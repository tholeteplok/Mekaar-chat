import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:mime/mime.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import '../../core/widgets/bubbles/bubble_media_helper.dart';
import '../models/message_model.dart';
import 'e2ee_service.dart';
import 'media_upload_service.dart';

/// Service untuk menangani pengunduhan, dekripsi E2EE, ekspor ke folder
/// publik 'Download/Mekaar/', dan peluncuran viewer dokumen eksternal.
class FileExportService {
  static const MethodChannel _installerChannel =
      MethodChannel('com.mekaar.mekaar_chat/installer');

  static const Map<String, String> _mimeExtMap = {
    'image/jpeg': 'jpg',
    'image/png': 'png',
    'image/webp': 'webp',
    'image/gif': 'gif',
    'image/bmp': 'bmp',
    'image/x-ms-bmp': 'bmp',
    'image/tiff': 'tiff',
    'image/avif': 'avif',
    'video/mp4': 'mp4',
    'video/quicktime': 'mov',
    'video/3gpp': '3gp',
    'video/webm': 'webm',
    'video/x-msvideo': 'avi',
    'audio/mp4': 'm4a',
    'audio/x-m4a': 'm4a',
    'audio/aac': 'm4a',
  };

  /// Kunci dekripsi media menggunakan helper kanonis [parseMediaPayload].
  static String resolveMediaKeyB64(Message message) {
    if (message.type == MessageType.file) {
      return message.fileMeta?.keyB64 ?? '';
    }
    return parseMediaPayload(message).fileKeyB64;
  }

  /// Nama & MIME ekspor kanonis anonim (EX-07).
  static ({String fileName, String? mimeType}) resolveExportMetadata(
    Message message, {
    List<int>? headerBytes,
  }) {
    if (message.type == MessageType.file) {
      final meta = message.fileMeta;
      return (
        fileName: meta?.fileName ?? 'dokumen',
        mimeType: meta?.mimeType,
      );
    }

    final local = message.createdAt.toLocal();
    final stamp = '${local.year.toString().padLeft(4, '0')}'
        '${local.month.toString().padLeft(2, '0')}'
        '${local.day.toString().padLeft(2, '0')}_'
        '${local.hour.toString().padLeft(2, '0')}'
        '${local.minute.toString().padLeft(2, '0')}'
        '${local.second.toString().padLeft(2, '0')}';

    final detectedMime = (headerBytes != null && headerBytes.isNotEmpty)
        ? lookupMimeType('x', headerBytes: headerBytes)
        : null;
    final detectedExt = detectedMime != null
        ? (_mimeExtMap[detectedMime] ?? extensionFromMime(detectedMime))
        : null;
    final uniqueSuffix = const Uuid().v4().substring(0, 8);

    switch (message.type) {
      case MessageType.image:
        final ext = (detectedExt != null && detectedExt.isNotEmpty)
            ? detectedExt
            : 'jpg';
        return (
          fileName: 'mekaar_foto_${stamp}_$uniqueSuffix.$ext',
          mimeType: detectedMime ?? 'image/jpeg',
        );
      case MessageType.video:
        final ext = (detectedExt != null && detectedExt.isNotEmpty)
            ? detectedExt
            : 'mp4';
        return (
          fileName: 'mekaar_video_${stamp}_$uniqueSuffix.$ext',
          mimeType: detectedMime ?? 'video/mp4',
        );
      case MessageType.voice:
        final ext = (detectedExt != null && detectedExt.isNotEmpty)
            ? detectedExt
            : 'm4a';
        return (
          fileName: 'mekaar_suara_${stamp}_$uniqueSuffix.$ext',
          mimeType: detectedMime ?? 'audio/mp4',
        );
      default:
        return (
          fileName: 'mekaar_berkas_${stamp}_$uniqueSuffix',
          mimeType: detectedMime,
        );
    }
  }

  /// Mendekripsi dan mengunduh berkas pesan ke cache lokal secara atomik dan
  /// terverifikasi (EX-07a): menolak menulis/mempercayai cache ciphertext tanpa kunci
  /// maupun berkas parsial tanpa penanda integritas `.ok`.
  static Future<File?> resolveOrDownloadFile(
    Message message, {
    @visibleForTesting
    Future<Uint8List?> Function(String url)? downloadBytesOverride,
    @visibleForTesting
    Future<Uint8List> Function(Uint8List bytes, String keyB64)?
        decryptBytesOverride,
    @visibleForTesting Future<Directory> Function()? tempDirOverride,
  }) async {
    final mediaUrl = message.mediaUrl;
    if (mediaUrl == null || mediaUrl.isEmpty) return null;

    final keyB64 = resolveMediaKeyB64(message);
    final requiresDecryption =
        message.isEncrypted ||
        mediaUrl.contains('/blobs/') ||
        mediaUrl.endsWith('.bin');
    if (requiresDecryption && keyB64.isEmpty) {
      return null;
    }

    // Cache file path
    final tempDir = tempDirOverride != null
        ? await tempDirOverride()
        : await getTemporaryDirectory();
    final safeFileName = message.type == MessageType.file
        ? (message.fileMeta?.fileName ?? 'dokumen')
            .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
        : 'media';
    final cachedFile =
        File('${tempDir.path}/mekaar_file_${message.id}_$safeFileName');
    final integrityMarker = File('${cachedFile.path}.ok');
    final partFile = File('${cachedFile.path}.part');

    if (await cachedFile.exists() &&
        await cachedFile.length() > 0 &&
        await integrityMarker.exists()) {
      return cachedFile;
    }

    // Hapus berkas cache yatim/parsial yang tidak memiliki penanda integritas
    if (await cachedFile.exists() && !await integrityMarker.exists()) {
      try {
        await cachedFile.delete();
      } catch (_) {}
    }

    try {
      final bytes = downloadBytesOverride != null
          ? await downloadBytesOverride(mediaUrl)
          : await MediaUploadService.downloadChatMediaBytes(
              mediaUrl,
              timeout: const Duration(seconds: 60),
              roomId: message.roomId,
              excludeDiagnostics: message.isViewOnce,
            );
      if (bytes == null || bytes.isEmpty) return null;

      final List<int> outputBytes;
      if (keyB64.isNotEmpty) {
        outputBytes = decryptBytesOverride != null
            ? await decryptBytesOverride(bytes, keyB64)
            : await E2eeService.instance.decryptMedia(bytes, keyB64);
      } else {
        outputBytes = bytes;
      }

      if (outputBytes.isEmpty) return null;

      await partFile.writeAsBytes(outputBytes, flush: true);
      if (await cachedFile.exists()) {
        await cachedFile.delete();
      }
      await partFile.rename(cachedFile.path);
      await integrityMarker.writeAsString('ok', flush: true);

      return cachedFile;
    } catch (_) {
      for (final orphan in [partFile, cachedFile, integrityMarker]) {
        try {
          if (await orphan.exists()) {
            await orphan.delete();
          }
        } catch (_) {}
      }
      return null;
    }
  }

  /// Mengekspor berkas pesan terdekripsi ke Download/Mekaar/ dengan metadata
  /// kanonis yang sesuai tipe pesan (EX-07).
  static Future<String?> exportMessageToDownloads(
    Message message,
    File file,
  ) async {
    List<int>? headerBytes;
    try {
      final collected = <int>[];
      await for (final chunk in file.openRead(0, 32)) {
        collected.addAll(chunk);
        if (collected.length >= 32) break;
      }
      headerBytes = collected;
    } catch (_) {}

    final exportMeta = resolveExportMetadata(
      message,
      headerBytes: headerBytes,
    );
    return exportToMekaarDownloads(
      file: file,
      fileName: exportMeta.fileName,
      mimeType: exportMeta.mimeType,
    );
  }

  /// Mengekspor berkas yang telah didekripsi ke folder publik Download/Mekaar/
  static Future<String?> exportToMekaarDownloads({
    required File file,
    required String fileName,
    String? mimeType,
  }) async {
    final safeName = fileName.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');

    if (Platform.isAndroid) {
      try {
        final result = await _installerChannel.invokeMethod<String>(
          'exportFileToMekaarDownloads',
          {
            'filePath': file.path,
            'fileName': safeName,
            'mimeType': mimeType,
          },
        );
        return result;
      } catch (_) {
        return null;
      }
    } else {
      // Platform lain (Windows/Linux/iOS/macOS)
      try {
        Directory? baseDir;
        if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
          baseDir = await getDownloadsDirectory();
        }
        baseDir ??= await getApplicationDocumentsDirectory();

        final mekaarDir = Directory('${baseDir.path}/Mekaar');
        if (!await mekaarDir.exists()) {
          await mekaarDir.create(recursive: true);
        }

        final targetFile = File('${mekaarDir.path}/$safeName');
        await file.copy(targetFile.path);
        return targetFile.path;
      } catch (_) {
        return null;
      }
    }
  }

  /// Membuka berkas dengan penampil dokumen bawaan sistem operasi.
  static Future<bool> openFileWithChooser({
    required File file,
    String? mimeType,
  }) async {
    if (Platform.isAndroid) {
      try {
        final result = await _installerChannel.invokeMethod<bool>(
          'openFileWithChooser',
          {
            'filePath': file.path,
            'mimeType': mimeType,
          },
        );
        return result ?? false;
      } catch (_) {
        return false;
      }
    } else if (Platform.isWindows) {
      try {
        await Process.run('explorer.exe', [file.path]);
        return true;
      } catch (_) {
        return false;
      }
    } else if (Platform.isLinux) {
      try {
        await Process.run('xdg-open', [file.path]);
        return true;
      } catch (_) {
        return false;
      }
    }
    return false;
  }
}
