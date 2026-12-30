import 'dart:convert';

import '../models/message_model.dart';

/// Jenis event *append-only* Protokol v2 (paritas 1:1 dengan `V2Payload` Rust).
enum V2AppendOnlyEventType {
  text('text'),
  media('media'),
  reaction('reaction'),
  edit('edit'),
  liveLocationUpdate('live_location_update');

  final String wireTag;
  const V2AppendOnlyEventType(this.wireTag);

  static V2AppendOnlyEventType fromWireTag(String tag) {
    return V2AppendOnlyEventType.values.firstWhere(
      (e) => e.wireTag == tag,
      orElse: () => throw FormatException('Tipe event v2 tidak dikenal: $tag'),
    );
  }
}

/// Titik lokasi langsung terakhir untuk satu sesi `live_location_update`.
class V2LiveLocationPoint {
  final String sessionId;
  final double lat;
  final double lng;
  final double accuracyM;
  final int expiresAtMs;
  final int updatedAtMs;
  final bool isActive;

  const V2LiveLocationPoint({
    required this.sessionId,
    required this.lat,
    required this.lng,
    required this.accuracyM,
    required this.expiresAtMs,
    this.updatedAtMs = 0,
    this.isActive = true,
  });
}

/// Codec amplop payload *append-only* v2 (`{"v": 2, "payload": {"type": "...", ...}}`).
///
/// Seluruh mutasi (`reaction`, `edit`, `live_location_update`) dikirim sebagai
/// event baru dengan `is_control_event = true` tanpa menimpa `messages.content`
/// di server (keputusan terkunci **D-7 A**).
class V2AppendOnlyEnvelope {
  final int version;
  final V2AppendOnlyEventType type;
  final Map<String, dynamic> payload;

  const V2AppendOnlyEnvelope._({
    required this.version,
    required this.type,
    required this.payload,
  });

  /// `true` untuk event kontrol (`reaction`, `edit`, `live_location_update`).
  bool get isControlEvent =>
      type == V2AppendOnlyEventType.reaction ||
      type == V2AppendOnlyEventType.edit ||
      type == V2AppendOnlyEventType.liveLocationUpdate;

  factory V2AppendOnlyEnvelope.text({
    required String body,
    String? replyToId,
  }) =>
      V2AppendOnlyEnvelope._(
        version: 2,
        type: V2AppendOnlyEventType.text,
        payload: {
          'type': V2AppendOnlyEventType.text.wireTag,
          'body': body,
          'reply_to_id': replyToId,
        },
      );

  factory V2AppendOnlyEnvelope.media({
    required Map<String, dynamic> attachment,
    String? caption,
    String? replyToId,
  }) =>
      V2AppendOnlyEnvelope._(
        version: 2,
        type: V2AppendOnlyEventType.media,
        payload: {
          'type': V2AppendOnlyEventType.media.wireTag,
          'attachment': attachment,
          'caption': caption,
          'reply_to_id': replyToId,
        },
      );

  factory V2AppendOnlyEnvelope.reaction({
    required String targetMessageId,
    required String emoji,
    required bool remove,
  }) =>
      V2AppendOnlyEnvelope._(
        version: 2,
        type: V2AppendOnlyEventType.reaction,
        payload: {
          'type': V2AppendOnlyEventType.reaction.wireTag,
          'target_message_id': targetMessageId,
          'emoji': emoji,
          'remove': remove,
        },
      );

  factory V2AppendOnlyEnvelope.edit({
    required String targetMessageId,
    required String newBody,
    required int editedAtMs,
  }) =>
      V2AppendOnlyEnvelope._(
        version: 2,
        type: V2AppendOnlyEventType.edit,
        payload: {
          'type': V2AppendOnlyEventType.edit.wireTag,
          'target_message_id': targetMessageId,
          'new_body': newBody,
          'edited_at_ms': editedAtMs,
        },
      );

  factory V2AppendOnlyEnvelope.liveLocationUpdate({
    required String sessionId,
    required double lat,
    required double lng,
    required double accuracyM,
    required int expiresAtMs,
    int? updatedAtMs,
    bool isActive = true,
  }) =>
      V2AppendOnlyEnvelope._(
        version: 2,
        type: V2AppendOnlyEventType.liveLocationUpdate,
        payload: {
          'type': V2AppendOnlyEventType.liveLocationUpdate.wireTag,
          'session_id': sessionId,
          'lat': lat,
          'lng': lng,
          'accuracy_m': accuracyM,
          'expires_at_ms': expiresAtMs,
          'updated_at_ms':
              updatedAtMs ?? DateTime.now().toUtc().millisecondsSinceEpoch,
          'is_active': isActive,
        },
      );

  String encodeJson() => jsonEncode({
        'v': version,
        'payload': payload,
      });

  static V2AppendOnlyEnvelope decodeJson(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Amplop event v2 harus objek JSON');
    }
    final v = decoded['v'];
    if (v != 2) {
      throw FormatException('Versi amplop event v2 tidak didukung: $v');
    }
    final payload = decoded['payload'];
    if (payload is! Map<String, dynamic>) {
      throw const FormatException('Payload event v2 tidak valid');
    }
    final typeTag = payload['type'];
    if (typeTag is! String) {
      throw const FormatException('Field payload.type wajib string');
    }
    return V2AppendOnlyEnvelope._(
      version: 2,
      type: V2AppendOnlyEventType.fromWireTag(typeTag),
      payload: Map<String, dynamic>.from(payload),
    );
  }
}

/// *Reducer* lokal idempoten untuk menerapkan event kontrol `edit` & `reaction`
/// ke [Message] tanpa menimpa baris `messages.content` secara *in-place* di server.
Message applyAppendOnlyControlEventToMessage({
  required Message target,
  required V2AppendOnlyEnvelope event,
  required String actorUserId,
}) {
  switch (event.type) {
    case V2AppendOnlyEventType.edit:
      final targetId = event.payload['target_message_id'] as String?;
      if (targetId != target.id) return target;
      final editedAtMs = (event.payload['edited_at_ms'] as num?)?.toInt();
      final newBody = event.payload['new_body'] as String?;
      if (editedAtMs == null || editedAtMs <= 0 || newBody == null) return target;
      final existingMs = target.editedAt?.toUtc().millisecondsSinceEpoch ?? 0;
      if (editedAtMs <= existingMs) return target;
      return target.copyWith(
        content: newBody,
        editedAt: DateTime.fromMillisecondsSinceEpoch(editedAtMs, isUtc: true),
      );

    case V2AppendOnlyEventType.reaction:
      final targetId = event.payload['target_message_id'] as String?;
      if (targetId != target.id) return target;
      final emoji = event.payload['emoji'] as String?;
      final remove = event.payload['remove'] as bool? ?? false;
      if (emoji == null || emoji.isEmpty) return target;

      final nextReactions = <String, List<String>>{};
      target.reactions.forEach((k, v) {
        nextReactions[k] = List<String>.from(v);
      });

      final users = nextReactions[emoji] ?? <String>[];
      if (remove) {
        users.removeWhere((id) => id == actorUserId);
        if (users.isEmpty) {
          nextReactions.remove(emoji);
        } else {
          nextReactions[emoji] = users;
        }
      } else {
        if (!users.contains(actorUserId)) {
          users.add(actorUserId);
        }
        nextReactions[emoji] = users;
      }
      return target.copyWith(reactions: nextReactions);

    case V2AppendOnlyEventType.text:
    case V2AppendOnlyEventType.media:
    case V2AppendOnlyEventType.liveLocationUpdate:
      return target;
  }
}

/// *Reducer* idempoten untuk memperbarui peta lokasi langsung & memangkas sesi kedaluwarsa.
/// Memakai `updatedAtMs` dan `isActive` agar penghentian dini ("Stop sharing")
/// dengan `expiresAtMs` lebih kecil tetap diterima (D-C1).
Map<String, V2LiveLocationPoint> applyLiveLocationEvent({
  required Map<String, V2LiveLocationPoint> current,
  required V2AppendOnlyEnvelope event,
  required int nowMs,
}) {
  final next = <String, V2LiveLocationPoint>{};
  current.forEach((k, v) {
    if (v.isActive && v.expiresAtMs > nowMs) {
      next[k] = v;
    }
  });
  if (event.type != V2AppendOnlyEventType.liveLocationUpdate) {
    return next;
  }
  final sessionId = event.payload['session_id'] as String?;
  final lat = (event.payload['lat'] as num?)?.toDouble();
  final lng = (event.payload['lng'] as num?)?.toDouble();
  final accuracyM = (event.payload['accuracy_m'] as num?)?.toDouble() ?? 0.0;
  final expiresAtMs = (event.payload['expires_at_ms'] as num?)?.toInt();
  final updatedAtMs = (event.payload['updated_at_ms'] as num?)?.toInt() ?? 0;
  final isActive = event.payload['is_active'] as bool? ?? true;
  if (sessionId == null || lat == null || lng == null || expiresAtMs == null) {
    return next;
  }
  final prev = current[sessionId];
  if (prev != null && prev.updatedAtMs > 0 && updatedAtMs <= 0) {
    return next;
  }
  if (prev != null && updatedAtMs > 0 && updatedAtMs <= prev.updatedAtMs) {
    return next;
  }
  if (!isActive || expiresAtMs <= nowMs) {
    next.remove(sessionId);
    return next;
  }
  if (prev != null &&
      updatedAtMs == 0 &&
      prev.updatedAtMs == 0 &&
      prev.expiresAtMs > expiresAtMs) {
    return next;
  }
  next[sessionId] = V2LiveLocationPoint(
    sessionId: sessionId,
    lat: lat,
    lng: lng,
    accuracyM: accuracyM,
    expiresAtMs: expiresAtMs,
    updatedAtMs: updatedAtMs,
    isActive: isActive,
  );
  return next;
}
