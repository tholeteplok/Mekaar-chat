import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../data/models/chat_draft_model.dart';
import '../../../data/services/local_message_database.dart';

final chatDraftsProvider =
    StateNotifierProvider<ChatDraftsNotifier, Map<String, ChatDraft>>((ref) {
  return ChatDraftsNotifier(LocalMessageDatabase.instance);
});

class ChatDraftsNotifier extends StateNotifier<Map<String, ChatDraft>> {
  final LocalMessageDatabase _db;
  final Map<String, Timer> _debounceTimers = {};
  final Map<String, int> _roomSessionEpochs = {};
  int _nextSessionEpoch = 1;

  ChatDraftsNotifier(this._db) : super({}) {
    _loadInitialDrafts();
  }

  /// Membuka epoch sesi baru untuk [roomId] dan mengembalikan tokennya (C24 / R9).
  /// Mutasi tertunda dari dispose layar lama tidak akan menimpa draf sesi baru.
  int enterRoomDraftSession(String roomId) {
    final epoch = _nextSessionEpoch++;
    _roomSessionEpochs[roomId] = epoch;
    return epoch;
  }

  /// Apakah [epoch] masih menjadi sesi aktif terkini untuk [roomId].
  bool isCurrentRoomDraftSession(String roomId, int epoch) =>
      _roomSessionEpochs[roomId] == epoch;

  /// Menyimpan draf hanya bila [epoch] masih menjadi sesi terkini untuk [roomId].
  void setDraftIfCurrentSession({
    required String roomId,
    required int epoch,
    required String content,
    String? replyToId,
    required bool isBurnOnExit,
    bool flushNow = false,
  }) {
    if (!isCurrentRoomDraftSession(roomId, epoch)) return;
    setDraft(
      roomId: roomId,
      content: content,
      replyToId: replyToId,
      isBurnOnExit: isBurnOnExit,
      flushNow: flushNow,
    );
  }

  Future<void> _loadInitialDrafts() async {
    try {
      final initialDrafts = await _db.getAllDrafts();
      if (mounted) {
        state = initialDrafts;
      }
    } catch (_) {}
  }

  /// Memperbarui draf obrolan.
  /// 
  /// Aturan Keamanan Anti-Forensik:
  /// Jika [isBurnOnExit] bernilai true, draf HANYA disimpan di RAM (volatile)
  /// dan TIDAK PERNAH menyentuh disk SQLite fisik.
  void setDraft({
    required String roomId,
    required String content,
    String? replyToId,
    required bool isBurnOnExit,
    bool flushNow = false,
  }) {
    if (roomId.trim().isEmpty) return;

    if (content.trim().isEmpty && replyToId == null) {
      deleteDraft(roomId);
      return;
    }

    final draft = ChatDraft(
      roomId: roomId,
      content: content,
      replyToId: replyToId,
      updatedAt: DateTime.now(),
    );

    // Update state RAM seketika untuk reaktivitas UI 0ms
    state = {...state, roomId: draft};

    // Kebijakan Anti-Forensik: Burn on Exit = ZERO DISK RESIDUE
    if (isBurnOnExit) {
      _debounceTimers[roomId]?.cancel();
      _debounceTimers.remove(roomId);
      return;
    }

    if (flushNow) {
      _debounceTimers[roomId]?.cancel();
      _debounceTimers.remove(roomId);
      unawaited(_db.saveDraft(roomId, content, replyToId: replyToId));
    } else {
      _debounceTimers[roomId]?.cancel();
      _debounceTimers[roomId] = Timer(const Duration(milliseconds: 400), () {
        _debounceTimers.remove(roomId);
        _db.saveDraft(roomId, content, replyToId: replyToId);
      });
    }
  }

  /// Menghapus draf obrolan dari memori RAM dan disk SQLCipher
  void deleteDraft(String roomId) {
    if (roomId.trim().isEmpty) return;

    _debounceTimers[roomId]?.cancel();
    _debounceTimers.remove(roomId);

    if (state.containsKey(roomId)) {
      final updated = Map<String, ChatDraft>.from(state)..remove(roomId);
      state = updated;
    }

    unawaited(_db.deleteDraft(roomId));
  }

  /// Menghapus draf hanya bila draf RAM tidak ada atau `updatedAt <= cutoffUtc`.
  /// Draf yang dibuat/diubah sesudah [cutoffUtc] dipertahankan penuh (RAM, timer, & disk).
  Future<void> deleteDraftUpTo(String roomId, DateTime cutoffUtc) async {
    if (roomId.trim().isEmpty) return;
    final cutoff = cutoffUtc.toUtc();
    final existing = state[roomId];
    if (existing != null && existing.updatedAt.toUtc().isAfter(cutoff)) {
      return;
    }

    _debounceTimers[roomId]?.cancel();
    _debounceTimers.remove(roomId);

    if (state.containsKey(roomId)) {
      final updated = Map<String, ChatDraft>.from(state)..remove(roomId);
      state = updated;
    }

    await _db.deleteDraftUpTo(roomId, cutoff);
  }

  /// Mengosongkan seluruh draf dari memori RAM seketika dan membatalkan
  /// seluruh timer debounce yang tertunda (pemberhentian residu memori).
  void clearMemoryDrafts() {
    for (final timer in _debounceTimers.values) {
      timer.cancel();
    }
    _debounceTimers.clear();
    state = {};
  }

  /// Memuat ulang draf dari database aktif (digunakan saat switchMode Decoy <-> Master).
  Future<void> reloadDrafts() async {
    clearMemoryDrafts();
    await _loadInitialDrafts();
  }

  @override
  void dispose() {
    for (final timer in _debounceTimers.values) {
      timer.cancel();
    }
    _debounceTimers.clear();
    super.dispose();
  }
}
