import 'dart:convert';

import '../models/message_model.dart';

/// Penjaga terpusat untuk payload kontrol internal E2EE (SKDM / SK Request).
///
/// Kontrak:
/// - Payload kontrol internal TIDAK BOLEH pernah tampil di UI obrolan, preview
///   daftar chat, penghitung belum dibaca, pencarian FTS, maupun notifikasi.
/// - Pesan `MessageType.system` biasa (bukan kontrol internal dan bukan
///   `is_control_event`) tetap dipertahankan.
class SystemControlPayloadGuard {
  SystemControlPayloadGuard._();

  static const Set<String> internalControlTypes = {
    'group_skdm',
    'group_sk_request',
    'group_sk_unavailable',
  };

  static const Set<String> appendOnlyV2ControlTypes = {
    'reaction',
    'edit',
    'live_location_update',
  };

  /// Mengembalikan `true` jika [content] adalah JSON payload kontrol internal
  /// (`group_skdm`, `group_sk_request`, atau `group_sk_unavailable`).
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

  /// Mengembalikan `true` jika [content] adalah amplop event kontrol
  /// *append-only* Protokol v2 (`reaction`, `edit`, `live_location_update`).
  ///
  /// Event ini TIDAK boleh ditampilkan sebagai bubble pesan maupun dihapus
  /// permanen dari server oleh sapuan kontrol SKDM.
  static bool isV2AppendOnlyControlPayload(String content) {
    final trimmed = content.trim();
    if (!trimmed.startsWith('{') || !trimmed.endsWith('}')) return false;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map || decoded['v'] != 2) return false;
      final payload = decoded['payload'];
      if (payload is! Map) return false;
      final type = payload['type'];
      return type is String && appendOnlyV2ControlTypes.contains(type);
    } catch (_) {
      return false;
    }
  }

  /// Deteksi pesan kontrol internal dari objek/field bertipe [MessageType].
  static bool isSystemControlMessage({
    required MessageType type,
    required String content,
    bool isControlEvent = false,
  }) {
    if (isControlEvent) return true;
    if (isV2AppendOnlyControlPayload(content)) return true;
    return type == MessageType.system && isInternalControlPayload(content);
  }

  /// Deteksi pesan kontrol internal dari baris mentah Supabase (`msg_type`).
  static bool isSystemControlRaw({
    required String msgType,
    required String content,
    bool isControlEvent = false,
  }) {
    if (isControlEvent) return true;
    if (isV2AppendOnlyControlPayload(content)) return true;
    return msgType == 'system' && isInternalControlPayload(content);
  }
}
