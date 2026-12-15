import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../auth/providers/auth_provider.dart';

/// Hasil operasi toggle semat (pin) pada daftar obrolan.
enum PinToggleResult { pinned, unpinned, limitReached }

/// Mengelola daftar ID obrolan tersemat (maksimal 3) secara lokal per akun
/// dan terisolasi penuh antara sesi Master dan Tamu/Decoy.
class PinnedRoomsNotifier extends StateNotifier<List<String>> {
  static const int maxPinnedRooms = 3;

  final String userId;
  final bool isGuest;
  late final Future<void> _initialLoadFuture;

  PinnedRoomsNotifier({
    required this.userId,
    required this.isGuest,
  }) : super(const []) {
    _initialLoadFuture = _load();
  }

  /// Menghasilkan kunci penyimpanan buram berbasis SHA-256 tanpa label persona plaintext (P-06).
  static String opaqueStorageKey({
    required String userId,
    required bool isGuest,
  }) {
    final digest = sha256
        .convert(utf8.encode('mekaar_pin_v2:$userId:${isGuest ? '1' : '0'}'))
        .toString();
    return 'pr_v2_${digest.substring(0, 16)}';
  }

  String get _storageKey =>
      opaqueStorageKey(userId: userId, isGuest: isGuest);

  String get _legacyStorageKey =>
      'pinned_rooms_${userId}_${isGuest ? 'decoy' : 'master'}';

  @visibleForTesting
  Future<void> get loadFuture => _initialLoadFuture;

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      var saved = prefs.getStringList(_storageKey);
      final legacy = prefs.getStringList(_legacyStorageKey);
      if ((saved == null || saved.isEmpty) &&
          legacy != null &&
          legacy.isNotEmpty) {
        saved = _normalize(legacy);
        await prefs.setStringList(_storageKey, saved);
      }
      if (legacy != null) {
        await prefs.remove(_legacyStorageKey);
      }
      final normalized = _normalize(saved ?? const <String>[]);
      if (mounted) {
        state = normalized;
      }
    } catch (_) {}
  }

  List<String> _normalize(Iterable<String> rawIds) {
    final result = <String>[];
    for (final id in rawIds) {
      if (id.isNotEmpty && !result.contains(id)) {
        result.add(id);
        if (result.length >= maxPinnedRooms) break;
      }
    }
    return List.unmodifiable(result);
  }

  Future<void> _persist(List<String> next) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (next.isEmpty) {
        await prefs.remove(_storageKey);
      } else {
        await prefs.setStringList(_storageKey, next);
      }
      await prefs.remove(_legacyStorageKey);
    } catch (_) {}
  }

  bool isPinned(String roomId) => state.contains(roomId);

  /// Menyematkan obrolan baru di urutan paling atas (jika belum mencapai batas 3)
  /// atau melepas sematan bila obrolan tersebut sudah disematkan.
  Future<PinToggleResult> togglePin(String roomId) async {
    await _initialLoadFuture;
    if (roomId.isEmpty) return PinToggleResult.unpinned;

    if (state.contains(roomId)) {
      final next = List<String>.unmodifiable(
        state.where((id) => id != roomId),
      );
      if (mounted) state = next;
      await _persist(next);
      return PinToggleResult.unpinned;
    }

    if (state.length >= maxPinnedRooms) {
      return PinToggleResult.limitReached;
    }

    final next = List<String>.unmodifiable([roomId, ...state]);
    if (mounted) state = next;
    await _persist(next);
    return PinToggleResult.pinned;
  }

  Future<void> unpin(String roomId) async {
    await _initialLoadFuture;
    if (roomId.isEmpty || !state.contains(roomId)) return;
    final next = List<String>.unmodifiable(
      state.where((id) => id != roomId),
    );
    if (mounted) state = next;
    await _persist(next);
  }

  Future<void> unpinMany(Iterable<String> roomIds) async {
    await _initialLoadFuture;
    final targets = roomIds.where((id) => id.isNotEmpty).toSet();
    if (targets.isEmpty) return;
    if (!state.any(targets.contains)) return;
    final next = List<String>.unmodifiable(
      state.where((id) => !targets.contains(id)),
    );
    if (mounted) state = next;
    await _persist(next);
  }
}

final pinnedRoomsProvider =
    StateNotifierProvider<PinnedRoomsNotifier, List<String>>((ref) {
      final userId = ref.watch(
        authProvider.select((s) => s.user?.id ?? 'anonymous'),
      );
      return PinnedRoomsNotifier(userId: userId, isGuest: false);
    });
