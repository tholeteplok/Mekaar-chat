import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/storage/mekaar_secure_storage.dart';
import '../services/supabase_service.dart';

class RoomScreenProtection {
  final bool effective;
  final bool callerEnabled;
  final int protectorCount;
  final int participantCount;
  final DateTime? lastChange;
  final bool isFromCache;

  const RoomScreenProtection({
    required this.effective,
    required this.callerEnabled,
    required this.protectorCount,
    required this.participantCount,
    required this.lastChange,
    this.isFromCache = false,
  });

  const RoomScreenProtection.failClosed()
    : effective = true,
      callerEnabled = true,
      protectorCount = 0,
      participantCount = 0,
      lastChange = null,
      isFromCache = true;

  bool get canShowProtectorCount => participantCount >= 3;

  String get statusLabel => canShowProtectorCount
      ? '$protectorCount dari $participantCount peserta mengaktifkan proteksi'
      : 'Proteksi ruang aktif';

  factory RoomScreenProtection.fromJson(Map<String, dynamic> json) {
    return RoomScreenProtection(
      effective: json['effective'] as bool? ?? true,
      callerEnabled: json['caller_enabled'] as bool? ?? true,
      protectorCount: (json['protector_count'] as num?)?.toInt() ?? 0,
      participantCount: (json['participant_count'] as num?)?.toInt() ?? 0,
      lastChange: DateTime.tryParse(json['last_change'] as String? ?? ''),
    );
  }
}

class ScreenProtectionRepository {
  final SupabaseService _supabase;

  ScreenProtectionRepository(this._supabase);

  Future<RoomScreenProtection> getRoomState(String roomId) async {
    final response = await _supabase.client.rpc(
      'get_room_screenshot_protection',
      params: {'p_room_id': roomId},
    );
    if (response is List && response.isNotEmpty) {
      return RoomScreenProtection.fromJson(
        Map<String, dynamic>.from(response.first as Map),
      );
    }
    return const RoomScreenProtection.failClosed();
  }

  Future<void> setRoomPreference(String roomId, bool enabled) async {
    await _supabase.client.rpc(
      'set_room_screenshot_protection',
      params: {'p_room_id': roomId, 'p_enabled': enabled},
    );
  }

  @visibleForTesting
  static String extractProtectionSignature(List<Map<String, dynamic>> rows) {
    if (rows.isEmpty) return '';
    final parts = rows
        .map(
          (r) =>
              '${r['profile_id'] ?? ''}:${r['screenshot_protection_enabled']}:${r['screenshot_protection_updated_at'] ?? ''}',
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
              '${r['id'] ?? ''}:${r['screenshot_protection_enabled']}:${r['screenshot_protection_updated_at'] ?? ''}',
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
  /// - Perubahan kolom `chat_rooms` selain `screenshot_protection_enabled` dan
  ///   `screenshot_protection_updated_at` menghasilkan signature identik sehingga tidak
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

class NativeScreenProtection {
  static const MethodChannel _methodChannel = MethodChannel(
    'com.mekaar.mekaar_chat/security',
  );
  static const EventChannel _captureChannel = EventChannel(
    'com.mekaar.mekaar_chat/screen_capture',
  );

  Stream<bool> get captureState => _captureChannel
      .receiveBroadcastStream()
      .map((event) => event == true)
      .handleError((_) => false);

  Future<void> setEnabled(bool enabled) async {
    try {
      await _methodChannel.invokeMethod(
        enabled ? 'enableSecureFlag' : 'disableSecureFlag',
      );
    } on PlatformException {
      // Unsupported platforms rely on the Flutter capture overlay.
    } on MissingPluginException {
      // Tests and desktop builds do not install the native bridge.
    }
  }
}

class ScreenProtectionController {
  final ScreenProtectionRepository repository;
  final NativeScreenProtection native;
  final FlutterSecureStorage _secureStorage;
  final Map<String, RoomScreenProtection> _states = {};
  final Map<String, StreamSubscription<void>> _subscriptions = {};
  final Map<String, int> _activeRoomReferences = {};
  final Set<String> _mandatorySurfaces = {};
  final StreamController<Map<String, RoomScreenProtection>> _stateController =
      StreamController.broadcast();

  ScreenProtectionController({
    required this.repository,
    required this.native,
    FlutterSecureStorage? secureStorage,
  }) : _secureStorage = secureStorage ?? MekaarSecureStorage.instance;

  /// Menghasilkan kunci terenkripsi buram berbasis SHA-256 per ruang (P-06).
  static String opaqueRoomCacheKey(String roomId) {
    final digest = sha256.convert(utf8.encode('mekaar_sp_v2:$roomId')).toString();
    return 'sp_room_${digest.substring(0, 16)}';
  }

  Future<String?> _readCachedEffectiveFlag(String cacheKey) async {
    try {
      return await _secureStorage.read(key: cacheKey);
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeCachedEffectiveFlag(String cacheKey, bool effective) async {
    try {
      await _secureStorage.write(
        key: cacheKey,
        value: effective ? '1' : '0',
      );
    } catch (_) {}
  }

  Stream<Map<String, RoomScreenProtection>> get states =>
      _stateController.stream;
  Stream<bool> get captureState => native.captureState;

  bool get hasProtectedSurface =>
      _mandatorySurfaces.isNotEmpty ||
      _activeRoomReferences.keys.any((roomId) => stateFor(roomId).effective);

  RoomScreenProtection stateFor(String roomId) =>
      _states[roomId] ?? const RoomScreenProtection.failClosed();

  Future<void> enterRoom(String roomId) async {
    _activeRoomReferences.update(
      roomId,
      (count) => count + 1,
      ifAbsent: () => 1,
    );
    _states.putIfAbsent(roomId, RoomScreenProtection.failClosed);
    await _applyNativeState();
    await refresh(roomId);
    _subscriptions[roomId] ??= repository
        .watchRoomChanges(roomId)
        .listen((_) => refresh(roomId), onError: (_) => _applyNativeState());
  }

  Future<void> leaveRoom(String roomId) async {
    final nextCount = (_activeRoomReferences[roomId] ?? 1) - 1;
    if (nextCount <= 0) {
      _activeRoomReferences.remove(roomId);
      await _subscriptions.remove(roomId)?.cancel();
    } else {
      _activeRoomReferences[roomId] = nextCount;
    }
    await _applyNativeState();
  }

  Future<void> enterMandatorySurface(String surfaceId) async {
    _mandatorySurfaces.add(surfaceId);
    await _applyNativeState();
  }

  Future<void> leaveMandatorySurface(String surfaceId) async {
    _mandatorySurfaces.remove(surfaceId);
    await _applyNativeState();
  }

  Future<void> refresh(String roomId) async {
    final cacheKey = opaqueRoomCacheKey(roomId);
    final legacyKey = 'screen_protection_room_$roomId';
    try {
      final state = await repository.getRoomState(roomId);
      _states[roomId] = state;
      await _writeCachedEffectiveFlag(cacheKey, state.effective);
      try {
        final prefs = await SharedPreferences.getInstance();
        if (prefs.containsKey(legacyKey)) {
          await prefs.remove(legacyKey);
        }
      } catch (_) {}
    } catch (_) {
      String? cachedFlag = await _readCachedEffectiveFlag(cacheKey);
      if (cachedFlag == null) {
        try {
          final prefs = await SharedPreferences.getInstance();
          final legacyCached = prefs.getBool(legacyKey);
          if (legacyCached != null) {
            cachedFlag = legacyCached ? '1' : '0';
            await _writeCachedEffectiveFlag(cacheKey, legacyCached);
            await prefs.remove(legacyKey);
          }
        } catch (_) {}
      }
      _states[roomId] = cachedFlag == '0'
          ? const RoomScreenProtection(
              effective: false,
              callerEnabled: false,
              protectorCount: 0,
              participantCount: 0,
              lastChange: null,
              isFromCache: true,
            )
          : const RoomScreenProtection.failClosed();
    }
    _stateController.add(Map.unmodifiable(_states));
    await _applyNativeState();
  }

  Future<void> setRoomPreference(String roomId, bool enabled) async {
    await repository.setRoomPreference(roomId, enabled);
    await refresh(roomId);
  }

  Future<void> _applyNativeState() {
    final roomRequiresProtection = _activeRoomReferences.keys.any(
      (roomId) => stateFor(roomId).effective,
    );
    return native.setEnabled(
      _mandatorySurfaces.isNotEmpty || roomRequiresProtection,
    );
  }

  Future<void> dispose() async {
    for (final subscription in _subscriptions.values) {
      await subscription.cancel();
    }
    await _stateController.close();
  }
}
