import 'dart:async';

import 'package:flutter/foundation.dart';
import '../services/supabase_service.dart';

class RoomForwardingProtection {
  final bool effective;
  final bool callerEnabled;
  final int protectorCount;
  final int participantCount;
  final DateTime? lastChange;
  final bool isFromCache;

  const RoomForwardingProtection({
    required this.effective,
    required this.callerEnabled,
    required this.protectorCount,
    required this.participantCount,
    required this.lastChange,
    this.isFromCache = false,
  });

  /// Fail-closed: kalau status belum diketahui/gagal dimuat, ANGGAP
  /// forwarding protection AKTIF (lebih aman salah menganggap terlindungi
  /// daripada salah menganggap tidak, persis prinsip RoomScreenProtection).
  const RoomForwardingProtection.failClosed()
      : effective = true,
        callerEnabled = true,
        protectorCount = 0,
        participantCount = 0,
        lastChange = null,
        isFromCache = true;

  factory RoomForwardingProtection.fromJson(Map<String, dynamic> json) {
    return RoomForwardingProtection(
      effective: json['effective'] as bool? ?? true,
      callerEnabled: json['caller_enabled'] as bool? ?? true,
      protectorCount: (json['protector_count'] as num?)?.toInt() ?? 0,
      participantCount: (json['participant_count'] as num?)?.toInt() ?? 0,
      lastChange: DateTime.tryParse(json['last_change'] as String? ?? ''),
    );
  }
}

class ForwardingProtectionRepository {
  final SupabaseService _supabase;

  ForwardingProtectionRepository(this._supabase);

  Future<RoomForwardingProtection> getRoomState(String roomId) async {
    final response = await _supabase.client.rpc(
      'get_room_forwarding_protection',
      params: {'p_room_id': roomId},
    );
    if (response is List && response.isNotEmpty) {
      return RoomForwardingProtection.fromJson(
        Map<String, dynamic>.from(response.first as Map),
      );
    }
    return const RoomForwardingProtection.failClosed();
  }

  Future<void> setRoomPreference(String roomId, bool enabled) async {
    await _supabase.client.rpc(
      'set_room_forwarding_protection',
      params: {'p_room_id': roomId, 'p_enabled': enabled},
    );
  }

  @visibleForTesting
  static String extractProtectionSignature(List<Map<String, dynamic>> rows) {
    if (rows.isEmpty) return '';
    final parts = rows
        .map(
          (r) =>
              '${r['profile_id'] ?? ''}:${r['forwarding_protection_enabled']}:${r['forwarding_protection_updated_at'] ?? ''}',
        )
        .toList()
      ..sort();
    return parts.join('|');
  }

  @visibleForTesting
  static String extractRoomPolicySignature(List<Map<String, dynamic>> rows) {
    if (rows.isEmpty) return '';
    final parts = rows
        .map(
          (r) =>
              '${r['id'] ?? ''}:${r['forwarding_protection_enabled']}:${r['forwarding_protection_updated_at'] ?? ''}',
        )
        .toList()
      ..sort();
    return parts.join('|');
  }

  /// Menggabungkan perubahan dari `room_participants` dan `chat_rooms` secara manual
  /// tanpa dependensi eksternal (`rxdart`/`async`).
  ///
  /// - Tidak memakai `skip(1)`: snapshot pertama langsung dibandingkan terhadap `null`
  ///   agar perubahan admin di antara `refresh()` awal `enterRoom` dan snapshot pertama
  ///   tidak tertelan.
  /// - Perubahan kolom `chat_rooms` selain `forwarding_protection_enabled` dan
  ///   `forwarding_protection_updated_at` menghasilkan signature identik sehingga tidak
  ///   memicu refresh RPC.
  /// - Membatalkan stream gabungan membatalkan kedua langganan di bawahnya.
  @visibleForTesting
  static Stream<void> mergeRoomChangeStreams({
    required Stream<List<Map<String, dynamic>>> participantRows,
    required Stream<List<Map<String, dynamic>>> roomRows,
  }) {
    StreamSubscription<List<Map<String, dynamic>>>? participantSub;
    StreamSubscription<List<Map<String, dynamic>>>? roomSub;
    String? lastParticipantSig;
    String? lastRoomSig;
    late final StreamController<void> controller;

    controller = StreamController<void>(
      onListen: () {
        participantSub = participantRows.listen(
          (rows) {
            final sig = extractProtectionSignature(rows);
            if (sig != lastParticipantSig) {
              lastParticipantSig = sig;
              if (!controller.isClosed) {
                controller.add(null);
              }
            }
          },
          onError: (Object err, StackTrace st) {
            if (!controller.isClosed) {
              controller.addError(err, st);
            }
          },
        );
        roomSub = roomRows.listen(
          (rows) {
            final sig = extractRoomPolicySignature(rows);
            if (sig != lastRoomSig) {
              lastRoomSig = sig;
              if (!controller.isClosed) {
                controller.add(null);
              }
            }
          },
          onError: (Object err, StackTrace st) {
            if (!controller.isClosed) {
              controller.addError(err, st);
            }
          },
        );
      },
      onCancel: () async {
        await Future.wait([
          if (participantSub != null) participantSub!.cancel(),
          if (roomSub != null) roomSub!.cancel(),
        ]);
      },
    );

    return controller.stream;
  }

  Stream<void> watchRoomChanges(String roomId) {
    final participantStream = _supabase.client
        .from('room_participants')
        .stream(primaryKey: ['room_id', 'profile_id'])
        .eq('room_id', roomId);
    final roomStream = _supabase.client
        .from('chat_rooms')
        .stream(primaryKey: ['id'])
        .eq('id', roomId);
    return mergeRoomChangeStreams(
      participantRows: participantStream,
      roomRows: roomStream,
    );
  }
}
