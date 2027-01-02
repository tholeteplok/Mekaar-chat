import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:path_provider/path_provider.dart';
import '../../../data/models/message_model.dart';
import '../../../data/models/vault_item.dart';
import '../../../data/services/aegis_shredder_service.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/media_upload_service.dart';
import '../../constants/media_attachment_limits.dart';
import '../../constants/typography.dart';
import '../../utils/e2ee_sentinel_presenter.dart';

/// Helper terpusat untuk me-resolve TextStyle pada bubble chat yang menjamin
/// penggunaan font aktif (dari preferensi pengguna atau tema bubble khusus)
/// melalui runtime loader GoogleFonts.
TextStyle resolveBubbleTextStyle({
  required Color color,
  double fontSize = 16,
  FontWeight fontWeight = FontWeight.w400,
  double height = 1.4,
  String? fontFamily,
  FontStyle? fontStyle,
  TextDecoration? decoration,
}) {
  final activeFont = (fontFamily != null && fontFamily.isNotEmpty)
      ? fontFamily
      : MekaarTypography.fontFamily;
  try {
    return GoogleFonts.getFont(
      activeFont,
      color: color,
      fontSize: fontSize,
      fontWeight: fontWeight,
      height: height,
      fontStyle: fontStyle,
      decoration: decoration,
    );
  } catch (_) {
    return TextStyle(
      fontFamily: activeFont,
      color: color,
      fontSize: fontSize,
      fontWeight: fontWeight,
      height: height,
      fontStyle: fontStyle,
      decoration: decoration,
    );
  }
}

/// Helper publik untuk mendapatkan atau mendekripsi file media pesan
Future<File?> getOrDecryptMedia({
  required String messageId,
  required String? url,
  required bool isEncrypted,
  required String fileKeyB64,
  String? roomId,
  bool isViewOnce = false,
}) => _getOrDecryptMedia(
  messageId: messageId,
  url: url,
  isEncrypted: isEncrypted,
  fileKeyB64: fileKeyB64,
  roomId: roomId,
  isViewOnce: isViewOnce,
);

/// In-memory cache untuk berkas media yang sudah selesai diunduh/didekripsi
/// Menghindari I/O disk berulang dan menghilangkan kedipan (flickering) saat widget di-rebuild.
final Map<String, File> _decryptedFileMemoryCache = <String, File>{};
final Map<String, Future<File?>> _inFlightMediaFutures =
    <String, Future<File?>>{};

/// Negative cache in-memory terikat `(messageId -> '$url|$effectiveKey')` agar
/// media yang gagal diunduh/didekripsi tidak memutar spinner atau mengunduh ulang
/// setiap kali widget rebuild selama kunci & URL masih sama.
final Map<String, String> _failedMediaSignatures = <String, String>{};

/// Cache in-memory rasio aspek media per `messageId` agar pesan lama yang
/// dimensinya sudah dibaca secara lokal tidak melompat ukuran saat scroll ulang.
final Map<String, double> _mediaAspectRatioCache = <String, double>{};

/// Mengambil rasio aspek (`width / height`) media yang sudah di-cache di RAM.
double? getCachedMediaAspectRatio(String messageId) =>
    _mediaAspectRatioCache[messageId];

/// Mendaftarkan rasio aspek media ke RAM cache bila kedua dimensi positif.
void registerMediaAspectRatio(String messageId, int? width, int? height) {
  if (messageId.isEmpty ||
      width == null ||
      height == null ||
      width <= 0 ||
      height <= 0) {
    return;
  }
  _mediaAspectRatioCache[messageId] = width / height;
}

/// Cache in-memory berkas thumbnail video per `messageId` agar pratinjau
/// video tampil langsung (tanpa kotak gelap polos sebelum diketuk Play).
final Map<String, File> _videoThumbnailMemoryCache = <String, File>{};

/// Mengambil berkas thumbnail video yang sudah di-cache di RAM.
File? getCachedVideoThumbnail(String messageId) {
  final cached = _videoThumbnailMemoryCache[messageId];
  if (cached != null && cached.existsSync()) return cached;
  return null;
}

/// Mendaftarkan berkas thumbnail video ke RAM cache bila berkas ada.
void registerVideoThumbnail(String messageId, File? thumbnailFile) {
  if (messageId.isEmpty ||
      thumbnailFile == null ||
      !thumbnailFile.existsSync()) {
    return;
  }
  _videoThumbnailMemoryCache[messageId] = thumbnailFile;
}

/// Direktori temporer yang di-cache di memori agar pengecekan disk dapat berjalan sinkron (0ms)
String? _cachedTempDirPath;

/// Menghapus seluruh entri cache media terdekripsi di RAM.
void clearDecryptedMediaMemoryCache() {
  _decryptedFileMemoryCache.clear();
  _inFlightMediaFutures.clear();
  _failedMediaSignatures.clear();
  _mediaAspectRatioCache.clear();
  _videoThumbnailMemoryCache.clear();
}

String _extractEffectiveMediaKey(String raw) {
  var effectiveKey = raw.trim();
  if (effectiveKey.startsWith('{') && effectiveKey.endsWith('}')) {
    try {
      final decoded = jsonDecode(effectiveKey);
      if (decoded is Map<String, dynamic> && decoded['key'] != null) {
        effectiveKey = decoded['key'].toString().trim();
      }
    } catch (_) {}
  }
  return effectiveKey;
}

/// Cek sinkron apakah media ini tidak layak diunduh/didekripsi atau sudah pernah
/// gagal untuk pasangan `(url, fileKeyB64)` yang sama pada sesi ini.
bool hasFailedMediaInMemory(
  String messageId, {
  required String? url,
  required bool isEncrypted,
  required String fileKeyB64,
}) {
  if (url == null || url.isEmpty) return true;
  final effectiveKey = _extractEffectiveMediaKey(fileKeyB64);
  if (isEncrypted &&
      (effectiveKey.isEmpty || E2eeSentinelPresenter.isSentinel(effectiveKey))) {
    return true;
  }
  return _failedMediaSignatures[messageId] == '$url|$effectiveKey';
}

@visibleForTesting
void markFailedMediaForTesting(
  String messageId, {
  required String url,
  required String fileKeyB64,
}) {
  final effectiveKey = _extractEffectiveMediaKey(fileKeyB64);
  _failedMediaSignatures[messageId] = '$url|$effectiveKey';
}

/// Inisialisasi awal direktori temporer (dapat dipanggil saat startup atau pre-warming)
Future<void> prewarmMediaCacheDir() async {
  try {
    final dir = await getTemporaryDirectory();
    _cachedTempDirPath = dir.path;
  } catch (_) {}
}

/// Mendaftarkan berkas lokal (misalnya media yang baru dikirim oleh pengguna)
/// ke memory cache seketika agar tidak terjadi kedipan / spinner pada pengirim.
void registerLocalMedia(String messageId, File file, {String? url}) {
  if (file.existsSync()) {
    _failedMediaSignatures.remove(messageId);
    _decryptedFileMemoryCache[messageId] = file;
    if (_cachedTempDirPath != null) {
      try {
        final ext = (url != null && url.isNotEmpty)
            ? (Uri.tryParse(url)?.pathSegments.isNotEmpty == true
                  ? Uri.tryParse(url)!.pathSegments.last.split('.').last
                  : file.path.split('.').last)
            : file.path.split('.').last;
        final targetPath = '$_cachedTempDirPath/decrypted_$messageId.$ext';
        if (file.path != targetPath) {
          final targetFile = File(targetPath);
          if (!targetFile.existsSync()) {
            file.copy(targetPath).catchError((_) => file);
          }
        }
      } catch (_) {}
    }
  }
}

int? _parsePositiveInt(dynamic raw) {
  if (raw == null) return null;
  int? value;
  if (raw is int) {
    value = raw;
  } else if (raw is num) {
    value = raw.isFinite ? raw.round() : null;
  } else if (raw is String) {
    value = int.tryParse(raw.trim());
  }
  return (value != null && value > 0) ? value : null;
}

/// Mengekstrak dimensi opsional (`w`, `h`) dari payload JSON media terenkripsi
/// agar pratinjau foto/video dapat mengikuti rasio asli tanpa mengubah kontrak
/// record [parseMediaPayload].
({int width, int height})? parseMediaDimensions(Message message) {
  if (E2eeSentinelPresenter.isSentinel(message.content)) return null;
  final content = message.content.trim();
  if (!content.startsWith('{') || !content.endsWith('}')) return null;
  try {
    final decoded = jsonDecode(content);
    if (decoded is Map<String, dynamic>) {
      final parsedWidth = _parsePositiveInt(decoded['w']);
      final parsedHeight = _parsePositiveInt(decoded['h']);
      if (parsedWidth != null && parsedHeight != null) {
        return (width: parsedWidth, height: parsedHeight);
      }
    }
  } catch (_) {}
  return null;
}

/// Parser payload media cerdas: mengekstrak fileKeyB64, caption, jenis media (sticker/gif),
/// dan albumId (untuk pengelompokan kolase foto jamak terenkripsi E2EE).
/// Kompatibel 100% dengan pesan E2EE JSON baru maupun pesan lawas plain text / raw key.
({
  String fileKeyB64,
  String caption,
  String? kind,
  String? albumId,
}) parseMediaPayload(Message message) {
  if (E2eeSentinelPresenter.isSentinel(message.content)) {
    return (
      fileKeyB64: '',
      caption: '',
      kind: null,
      albumId: null,
    );
  }
  final content = message.content.trim();
  if (content.startsWith('{') && content.endsWith('}')) {
    try {
      final decoded = jsonDecode(content);
      if (decoded is Map<String, dynamic>) {
        final rawKind = decoded['kind'] as String?;
        final normalizedKind = (rawKind == 'sticker' || rawKind == 'gif')
            ? rawKind
            : null;
        final rawAlbumId = (decoded['album_id'] as String?)?.trim();
        return (
          fileKeyB64: decoded['key'] as String? ?? '',
          caption: decoded['caption'] as String? ?? '',
          kind: normalizedKind,
          albumId: (rawAlbumId != null && rawAlbumId.isNotEmpty)
              ? rawAlbumId
              : null,
        );
      }
    } catch (_) {}
  }
  // Fallback: pesan legacy
  if (message.isEncrypted) {
    return (
      fileKeyB64: message.content,
      caption: '',
      kind: null,
      albumId: null,
    );
  } else {
    return (
      fileKeyB64: '',
      caption: message.content,
      kind: null,
      albumId: null,
    );
  }
}

/// Mengekstrak `album_id` dari payload media terenkripsi (jika pesan bagian dari album).
String? parseMediaAlbumId(Message message) => parseMediaPayload(message).albumId;

/// Mengenali jenis stiker/GIF dari berkas sementara hasil keyboard rich content (Gboard Emoji Kitchen / GIF).
String? inferKeyboardMediaKind(String filePath) {
  if (filePath.isEmpty) return null;
  final normalized = filePath.replaceAll('\\', '/');
  final fileName = normalized.split('/').last.toLowerCase();
  if (!fileName.startsWith('gboard_')) return null;
  if (fileName.endsWith('.gif')) return 'gif';
  return 'sticker';
}

/// Menentukan secara deterministik apakah pesan gambar merupakan stiker (Dapur Emoji/keyboard) atau GIF.
bool isStickerOrGifMessage(Message msg) {
  if (msg.type != MessageType.image) return false;
  if (msg.isViewOnce) return false;

  final payload = parseMediaPayload(msg);
  if (payload.kind == 'sticker' || payload.kind == 'gif') {
    return true;
  }

  final url = (msg.mediaUrl ?? '').toLowerCase();
  final content = msg.content.toLowerCase();
  if (url.contains('gboard_') || content.contains('gboard_')) return true;
  if ((url.endsWith('.gif') ||
          url.endsWith('.webp') ||
          url.contains('.gif?') ||
          url.contains('.webp?')) &&
      (msg.content.isEmpty ||
          msg.content == msg.mediaUrl ||
          msg.isEncrypted)) {
    return true;
  }
  return false;
}

/// Predikat tunggal kelayakan penyimpanan pesan ke Brankas Berkas.
///
/// Menolak pesan terhapus, media sekali-lihat (`isViewOnce`), stiker/GIF
/// keyboard, tipe non-media, serta berkas dokumen di luar daftar ekstensi umum.
bool isMessageEligibleForVault(Message message) {
  if (message.isDeleted || message.isSilentDeleted || message.isViewOnce) {
    return false;
  }
  final url = message.mediaUrl;
  if (url == null || url.trim().isEmpty) {
    return false;
  }

  switch (message.type) {
    case MessageType.image:
      final payload = parseMediaPayload(message);
      if (payload.kind == 'sticker' || payload.kind == 'gif') {
        return false;
      }
      final lowerUrl = url.toLowerCase();
      final lowerContent = message.content.toLowerCase();
      if (lowerUrl.contains('gboard_') || lowerContent.contains('gboard_')) {
        return false;
      }
      return true;
    case MessageType.video:
    case MessageType.voice:
      return true;
    case MessageType.file:
      return MediaAttachmentLimits.isAllowedVaultDocumentExtension(
        message.fileMeta?.fileName,
      );
    case MessageType.text:
    case MessageType.location:
    case MessageType.system:
      return false;
  }
}

const List<String> _vaultShortMonths = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'Mei',
  'Jun',
  'Jul',
  'Agu',
  'Sep',
  'Okt',
  'Nov',
  'Des',
];

String _formatVaultTimestamp(DateTime dt) {
  final local = dt.toLocal();
  final day = local.day.toString().padLeft(2, '0');
  final month = _vaultShortMonths[local.month - 1];
  final year = local.year;
  final hour = local.hour.toString().padLeft(2, '0');
  final minute = local.minute.toString().padLeft(2, '0');
  return '$day $month $year, $hour.$minute';
}

String _extractCanonicalUrlExtension(
  String? url,
  Set<String> allowedExtensions,
  String fallback,
) {
  if (url == null || url.trim().isEmpty) return fallback;
  final uri = Uri.tryParse(url.trim());
  final lastSegment = (uri != null && uri.pathSegments.isNotEmpty)
      ? uri.pathSegments.last
      : url.trim().split('/').last;
  final ext = MediaAttachmentLimits.extractFileExtension(lastSegment);
  if (allowedExtensions.contains(ext)) {
    return ext;
  }
  return fallback;
}

/// Menurunkan nama tampilan, [VaultFileType], dan MIME type kanonis dari pesan
/// sumber agar item Brankas tidak pernah bernama `decrypted_*.bin`.
({VaultFileType fileType, String mimeType, String fileName})
resolveVaultMetadataForMessage(
  Message message, {
  required String senderName,
  DateTime? savedAt,
}) {
  final formattedDate = _formatVaultTimestamp(savedAt ?? DateTime.now());
  final effectiveSender =
      senderName.trim().isNotEmpty ? senderName.trim() : 'Pengguna';

  switch (message.type) {
    case MessageType.file:
      final meta = message.fileMeta;
      final rawName = meta?.fileName.trim();
      final fileName = (rawName != null && rawName.isNotEmpty)
          ? rawName
          : 'Dokumen dari $effectiveSender — $formattedDate.pdf';
      final rawMime = meta?.mimeType?.trim();
      final mimeType = (rawMime != null && rawMime.isNotEmpty)
          ? rawMime
          : VaultFileType.inferMimeType(
              fileName,
              fallbackType: VaultFileType.document,
            );
      return (
        fileType: VaultFileType.document,
        mimeType: mimeType,
        fileName: fileName,
      );

    case MessageType.image:
      final ext = _extractCanonicalUrlExtension(
        message.mediaUrl,
        const {'jpg', 'jpeg', 'png', 'webp', 'gif', 'heic'},
        'jpg',
      );
      final fileName = 'Foto dari $effectiveSender — $formattedDate.$ext';
      return (
        fileType: VaultFileType.image,
        mimeType: VaultFileType.inferMimeType(
          fileName,
          fallbackType: VaultFileType.image,
        ),
        fileName: fileName,
      );

    case MessageType.video:
      final ext = _extractCanonicalUrlExtension(
        message.mediaUrl,
        const {'mp4', 'mov', 'mkv', 'webm', '3gp'},
        'mp4',
      );
      final fileName = 'Video dari $effectiveSender — $formattedDate.$ext';
      return (
        fileType: VaultFileType.video,
        mimeType: VaultFileType.inferMimeType(
          fileName,
          fallbackType: VaultFileType.video,
        ),
        fileName: fileName,
      );

    case MessageType.voice:
      final ext = _extractCanonicalUrlExtension(
        message.mediaUrl,
        const {'m4a', 'mp3', 'aac', 'wav', 'ogg', 'opus'},
        'm4a',
      );
      final fileName =
          'Rekaman Suara dari $effectiveSender — $formattedDate.$ext';
      return (
        fileType: VaultFileType.audio,
        mimeType: VaultFileType.inferMimeType(
          fileName,
          fallbackType: VaultFileType.audio,
        ),
        fileName: fileName,
      );

    case MessageType.text:
    case MessageType.location:
    case MessageType.system:
      return (
        fileType: VaultFileType.other,
        mimeType: 'application/octet-stream',
        fileName: 'Berkas dari $effectiveSender — $formattedDate.bin',
      );
  }
}

/// Mendapatkan file media dari RAM memory cache atau disk cache lokal secara sinkron (0ms).
/// Menghilangkan kedipan (flicker) layout saat layar chat baru dibuka.
File? getDecryptedFromMemory(String messageId, [String? url]) {
  // 1. Cek memory cache tercepat di RAM
  final cached = _decryptedFileMemoryCache[messageId];
  if (cached != null && cached.existsSync()) {
    return cached;
  }

  // 2. Jika path temp sudah diketahui, lakukan pengecekan sinkron ke disk
  if (_cachedTempDirPath != null) {
    try {
      String? ext;
      if (url != null && url.isNotEmpty) {
        final uri = Uri.tryParse(url);
        if (uri != null && uri.pathSegments.isNotEmpty) {
          ext = uri.pathSegments.last.split('.').last;
        }
      }

      if (ext != null && ext.isNotEmpty) {
        final directCheck = File(
          '$_cachedTempDirPath/decrypted_$messageId.$ext',
        );
        if (directCheck.existsSync() && directCheck.lengthSync() > 0) {
          _decryptedFileMemoryCache[messageId] = directCheck;
          return directCheck;
        }
      }

      // Cek kemungkinan ekstensi umum jika url tidak memuat ekstensi pasti
      for (final candidateExt in const [
        'jpg',
        'png',
        'jpeg',
        'webp',
        'mp4',
        'bin',
      ]) {
        final candidate = File(
          '$_cachedTempDirPath/decrypted_$messageId.$candidateExt',
        );
        if (candidate.existsSync() && candidate.lengthSync() > 0) {
          _decryptedFileMemoryCache[messageId] = candidate;
          return candidate;
        }
      }
    } catch (_) {}
  } else {
    // Picu prewarm di latar belakang untuk query berikutnya
    prewarmMediaCacheDir();
  }

  return null;
}

@visibleForTesting
void setDecryptedTempDirPathForTesting(String? path) {
  _cachedTempDirPath = path;
}

@visibleForTesting
void setDecryptedMemoryCacheForTesting(String messageId, File file) {
  _failedMediaSignatures.remove(messageId);
  _decryptedFileMemoryCache[messageId] = file;
}

@visibleForTesting
void clearDecryptedMemoryCacheForTesting() {
  _decryptedFileMemoryCache.clear();
  _failedMediaSignatures.clear();
  _mediaAspectRatioCache.clear();
  _videoThumbnailMemoryCache.clear();
}

// Helper function to download, decrypt, and cache E2EE media locally with memory caching.
Future<File?> _getOrDecryptMedia({
  required String messageId,
  required String? url,
  required bool isEncrypted,
  required String fileKeyB64,
  String? roomId,
  bool isViewOnce = false,
}) async {
  if (hasFailedMediaInMemory(
    messageId,
    url: url,
    isEncrypted: isEncrypted,
    fileKeyB64: fileKeyB64,
  )) {
    return null;
  }

  final effectiveKey = _extractEffectiveMediaKey(fileKeyB64);

  // 1. Cek memory cache tercepat (0ms delay)
  final inMemory = getDecryptedFromMemory(messageId, url);
  if (inMemory != null && inMemory.existsSync()) {
    _failedMediaSignatures.remove(messageId);
    return inMemory;
  }

  // 2. Cegah request berulang yang sedang berjalan (in-flight deduplication)
  if (_inFlightMediaFutures.containsKey(messageId)) {
    return _inFlightMediaFutures[messageId]!;
  }

  final future = _doGetOrDecryptMedia(
    messageId: messageId,
    url: url,
    isEncrypted: isEncrypted,
    fileKeyB64: effectiveKey,
    roomId: roomId,
    isViewOnce: isViewOnce,
  );
  _inFlightMediaFutures[messageId] = future;

  try {
    final result = await future;
    if (result != null) {
      _failedMediaSignatures.remove(messageId);
      _decryptedFileMemoryCache[messageId] = result;
    } else {
      _failedMediaSignatures[messageId] = '$url|$effectiveKey';
    }
    return result;
  } finally {
    _inFlightMediaFutures.remove(messageId);
  }
}

Future<File?> _doGetOrDecryptMedia({
  required String messageId,
  required String? url,
  required bool isEncrypted,
  required String fileKeyB64,
  String? roomId,
  bool isViewOnce = false,
}) async {
  if (url == null || url.isEmpty) return null;

  try {
    // Ekstrak effective key jika fileKeyB64 berupa JSON payload
    String effectiveKey = fileKeyB64.trim();
    if (effectiveKey.startsWith('{') && effectiveKey.endsWith('}')) {
      try {
        final decoded = jsonDecode(effectiveKey);
        if (decoded is Map<String, dynamic> && decoded['key'] != null) {
          effectiveKey = decoded['key'] as String;
        }
      } catch (_) {}
    }

    final tempDir = await getTemporaryDirectory();
    _cachedTempDirPath = tempDir.path;
    final uri = Uri.parse(url);
    final ext = uri.pathSegments.isNotEmpty
        ? uri.pathSegments.last.split('.').last
        : 'bin';
    final cachedFile = File('${tempDir.path}/decrypted_$messageId.$ext');

    if (await cachedFile.exists() && await cachedFile.length() > 0) {
      return cachedFile;
    }

    final bytes = await MediaUploadService.downloadChatMediaBytes(
      url,
      roomId: roomId,
      excludeDiagnostics: isViewOnce,
    );
    if (bytes == null || bytes.isEmpty) return null;

    if (effectiveKey.isNotEmpty) {
      final decryptedBytes = await E2eeService.instance.decryptMedia(
        bytes,
        effectiveKey,
      );
      await cachedFile.writeAsBytes(decryptedBytes);
    } else {
      await cachedFile.writeAsBytes(bytes);
    }

    return cachedFile;
  } catch (_) {
    return null;
  }
}

/// Utilitas pembersihan cache media terdekripsi per-pesan (`decrypted_<messageId>.*`) (P-10).
class BubbleMediaHelper {
  const BubbleMediaHelper._();

  /// Memusnahkan seluruh berkas cache `decrypted_<messageId>.*` di direktori temp
  /// melalui [AegisShredderService] segera saat pesan dihapus, kedaluwarsa, atau
  /// selesai dibuka pada mode sekali-lihat (view-once).
  static Future<int> shredDecryptedCacheForMessage(
    String messageId, {
    Directory? tempDirOverride,
  }) async {
    if (messageId.trim().isEmpty) return 0;
    try {
      final tempDir = tempDirOverride ?? await getTemporaryDirectory();
      if (!await tempDir.exists()) return 0;

      final exactName = 'decrypted_$messageId';
      final prefix = 'decrypted_${messageId}.';
      var shreddedCount = 0;

      await for (final entity in tempDir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.path.split(Platform.pathSeparator).last;
        if (name == exactName || name.startsWith(prefix)) {
          try {
            await AegisShredderService.instance.shredFile(entity.path);
          } catch (_) {
            try {
              if (await entity.exists()) {
                await entity.delete();
              }
            } catch (_) {}
          }
          shreddedCount++;
        }
      }
      return shreddedCount;
    } catch (_) {
      return 0;
    }
  }
}
