import 'dart:convert';

import '../models/message_model.dart';

/// Penjaga terpusat untuk payload kontrol internal E2EE (SKDM / SK Request).
///
/// Kontrak (backport v1 — migrasi mulus v1/v2):
/// - Satu sumber kebenaran untuk mendeteksi `group_skdm` dan `group_sk_request`
///   di seluruh jalur kirim maupun terima klien v1.
/// - Deteksi didasarkan pada tipe JSON payload (bukan semata `MessageType.system`)
///   sehingga pesan sistem sah untuk pengguna tetap tampil.
/// - Payload kontrol internal TIDAK BOLEH pernah tampil di UI obrolan, preview
///   daftar chat, penghitung belum dibaca, pencarian FTS, maupun notifikasi.
class SystemControlPayloadGuard {
  SystemControlPayloadGuard._();

  static const Set<String> internalControlTypes = {
    'group_skdm',
    'group_sk_request',
  };

  /// Mengembalikan `true` jika [content] adalah JSON payload kontrol internal
  /// (`group_skdm` atau `group_sk_request`).
  static bool isInternalControlPayload(String content) {
    final trimmed = content.trim();
    if (!trimmed.startsWith('{') || !trimmed.endsWith('}')) return false;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map) return false;
      final type = decoded['type'];
      return type is String && internalControlTypes.contains(type);
    } catch (_) {
      return false;
    }
  }

  /// Deteksi pesan kontrol internal dari objek/field bertipe [MessageType].
  static bool isSystemControlMessage({
    required MessageType type,
    required String content,
  }) {
    return type == MessageType.system && isInternalControlPayload(content);
  }

  /// Deteksi pesan kontrol internal dari baris mentah Supabase / SQLite (`msg_type`).
  static bool isSystemControlRaw({
    required String msgType,
    required String content,
  }) {
    return msgType == 'system' && isInternalControlPayload(content);
  }
}
