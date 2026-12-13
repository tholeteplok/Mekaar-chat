/// Utilitas deteksi berkas video berdasarkan MIME type, nama berkas, atau jalur.
abstract final class VideoFileDetector {
  static const Set<String> _videoExtensions = <String>{
    'mp4',
    'mov',
    'mkv',
    'webm',
    'm4v',
    'avi',
    '3gp',
  };

  /// Mengembalikan `true` bila [mimeType], [fileName], atau [path] merujuk ke berkas video.
  static bool isVideo({
    String? mimeType,
    String? fileName,
    String? path,
  }) {
    final normalizedMime = mimeType?.trim().toLowerCase() ?? '';
    if (normalizedMime.startsWith('video/')) {
      return true;
    }
    return _hasVideoExtension(fileName) || _hasVideoExtension(path);
  }

  static bool _hasVideoExtension(String? raw) {
    if (raw == null || raw.trim().isEmpty) return false;
    final clean = raw.trim().toLowerCase().split('?').first;
    final dotIdx = clean.lastIndexOf('.');
    if (dotIdx == -1 || dotIdx == clean.length - 1) return false;
    final ext = clean.substring(dotIdx + 1);
    return _videoExtensions.contains(ext);
  }
}
