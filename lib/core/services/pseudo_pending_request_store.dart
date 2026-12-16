import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/models/chat_request_model.dart';
import '../storage/mekaar_secure_storage.dart';

/// Adapter abstrak baca/tulis/hapus berbasis key-value agar penyimpanan aman
/// dan migrasi penyimpanan lama dapat diinjeksi pada pengujian.
abstract class PendingRequestKeyValueAdapter {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class _SecureStorageAdapter implements PendingRequestKeyValueAdapter {
  final FlutterSecureStorage _storage;

  const _SecureStorageAdapter(this._storage);

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

class _LegacySharedPreferencesAdapter implements PendingRequestKeyValueAdapter {
  const _LegacySharedPreferencesAdapter();

  @override
  Future<String?> read(String key) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(key);
  }

  @override
  Future<void> write(String key, String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(key, value);
  }

  @override
  Future<void> delete(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(key);
  }
}

/// Penyimpanan lokal aman persisten untuk permintaan obrolan pending semu
/// ketika pengguna menambah/memindai akun yang merupakan kontak vault pada sesi Guest.
///
/// Tampilan, pesan duplikasi, pembatalan, dan kedaluwarsa 7 hari dibuat identik
/// dengan permintaan pending sungguhan di [ChatRequestRepository].
class PseudoPendingRequestStore {
  static const String storageKey = 'pending_chat_requests_v1';
  static const String legacyPrefKey = 'guest_pseudo_pending_chat_requests_v1';
  static const Duration expiryDuration = Duration(days: 7);
  static const String duplicatePendingError =
      'Anda sudah mengirim permintaan chat sebelumnya. Tunggu persetujuan.';

  static final PseudoPendingRequestStore instance = PseudoPendingRequestStore();

  final PendingRequestKeyValueAdapter _secureStorage;
  final PendingRequestKeyValueAdapter _legacyStorage;
  bool _migrationDone = false;

  PseudoPendingRequestStore({
    PendingRequestKeyValueAdapter? secureStorage,
    PendingRequestKeyValueAdapter? legacyStorage,
  }) : _secureStorage =
           secureStorage ??
           const _SecureStorageAdapter(MekaarSecureStorage.instance),
       _legacyStorage =
           legacyStorage ?? const _LegacySharedPreferencesAdapter();

  bool _isExpired(ChatRequest req, DateTime nowUtc) =>
      req.isExpiredAt(now: nowUtc);

  List<ChatRequest> _decodeList(String? raw) {
    if (raw == null || raw.isEmpty) return <ChatRequest>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <ChatRequest>[];
      return decoded
          .whereType<Map>()
          .map((m) => ChatRequest.fromMap(Map<String, dynamic>.from(m)))
          .toList();
    } catch (_) {
      return <ChatRequest>[];
    }
  }

  Future<void> _saveAll(List<ChatRequest> requests) async {
    await _secureStorage.write(
      storageKey,
      jsonEncode(requests.map((r) => r.toMap()).toList()),
    );
  }

  /// Migrasi satu kali nilai lama dari SharedPreferences ke penyimpanan aman.
  /// Menggabungkan dengan isi aman yang sudah ada, deduplikasi per
  /// `senderId + receiverId` (menyimpan yang terbaru), menulis ke penyimpanan aman
  /// terlebih dahulu, lalu menghapus kunci polos hanya sesudah tulis aman berhasil.
  Future<void> _migrateLegacyIfNeeded() async {
    if (_migrationDone) return;

    final legacyRaw = await _legacyStorage.read(legacyPrefKey);
    if (legacyRaw == null || legacyRaw.isEmpty) {
      _migrationDone = true;
      return;
    }

    final legacyList = _decodeList(legacyRaw);
    final secureRaw = await _secureStorage.read(storageKey);
    final secureList = _decodeList(secureRaw);

    final merged = <String, ChatRequest>{};

    bool hasProfile(ChatRequest req) =>
        (req.receiverUsername != null && req.receiverUsername!.isNotEmpty) ||
        (req.receiverAvatarUrl != null && req.receiverAvatarUrl!.isNotEmpty);

    void mergeEntry(ChatRequest candidate, {required bool preferOnTie}) {
      final key = '${candidate.senderId}::${candidate.receiverId}';
      final existing = merged[key];
      if (existing == null) {
        merged[key] = candidate;
        return;
      }
      final cmp = candidate.createdAt.toUtc().compareTo(
        existing.createdAt.toUtc(),
      );
      if (cmp > 0) {
        merged[key] = candidate;
      } else if (cmp == 0 &&
          preferOnTie &&
          (hasProfile(candidate) || !hasProfile(existing))) {
        merged[key] = candidate;
      }
    }

    for (final item in legacyList) {
      mergeEntry(item, preferOnTie: false);
    }
    for (final item in secureList) {
      mergeEntry(item, preferOnTie: true);
    }

    await _saveAll(merged.values.toList());
    await _legacyStorage.delete(legacyPrefKey);
    _migrationDone = true;
  }

  Future<List<ChatRequest>> _loadAndPruneAll(DateTime nowUtc) async {
    await _migrateLegacyIfNeeded();
    final raw = await _secureStorage.read(storageKey);
    final all = _decodeList(raw);
    if (all.isEmpty) return const <ChatRequest>[];

    final active = all.where((r) => !_isExpired(r, nowUtc)).toList();
    if (active.length != all.length) {
      await _saveAll(active);
    }
    return active;
  }

  /// Mengambil daftar pending semu aktif (< 7 hari) milik [senderId] (bila diberikan),
  /// diurutkan berdasarkan `createdAt` menurun.
  Future<List<ChatRequest>> listActive({
    String? senderId,
    DateTime? now,
  }) async {
    final nowUtc = (now ?? DateTime.now()).toUtc();
    final active = await _loadAndPruneAll(nowUtc);
    final filtered = senderId == null
        ? List<ChatRequest>.from(active)
        : active.where((r) => r.senderId == senderId).toList();
    filtered.sort(
      (a, b) => b.createdAt.toUtc().compareTo(a.createdAt.toUtc()),
    );
    return filtered;
  }

  Future<bool> hasActivePendingFor(
    String receiverId, {
    String? senderId,
    DateTime? now,
  }) async {
    final active = await listActive(senderId: senderId, now: now);
    return active.any((r) => r.receiverId == receiverId && r.isPending);
  }

  /// Membuat permintaan pending semu yang persisten di penyimpanan aman.
  /// Melempar pesan duplikasi yang sama dengan [ChatRequestRepository.sendChatRequest]
  /// jika sudah ada pending semu aktif milik [senderId] untuk [receiverId].
  Future<ChatRequest> createPseudoPending({
    required String senderId,
    required String receiverId,
    required String invitationNote,
    bool viaQrCode = false,
    String? receiverUsername,
    String? receiverAvatarUrl,
    DateTime? now,
  }) async {
    final trimmedNote = invitationNote.trim();
    if (!viaQrCode && trimmedNote.length < 10) {
      throw Exception('Keterangan undangan wajib diisi minimal 10 karakter');
    }
    if (trimmedNote.isEmpty) {
      throw Exception('Keterangan undangan tidak boleh kosong');
    }

    final nowUtc = (now ?? DateTime.now()).toUtc();
    final allActive = await _loadAndPruneAll(nowUtc);
    final hasDuplicate = allActive.any(
      (r) =>
          r.senderId == senderId &&
          r.receiverId == receiverId &&
          r.isPending,
    );
    if (hasDuplicate) {
      throw Exception(duplicatePendingError);
    }

    final request = ChatRequest(
      id: 'pseudo_${nowUtc.microsecondsSinceEpoch}_$receiverId',
      senderId: senderId,
      receiverId: receiverId,
      invitationNote: trimmedNote,
      status: 'pending',
      viaQrCode: viaQrCode,
      createdAt: nowUtc,
      updatedAt: nowUtc,
      receiverUsername: receiverUsername,
      receiverAvatarUrl: receiverAvatarUrl,
    );

    await _saveAll([...allActive, request]);
    return request;
  }

  /// Membatalkan satu permintaan pending semu berdasarkan [requestId].
  /// Jika sudah kedaluwarsa/hilang, selesai tanpa error.
  Future<void> cancelPseudoPending(
    String requestId, {
    String? senderId,
    DateTime? now,
  }) async {
    final nowUtc = (now ?? DateTime.now()).toUtc();
    final allActive = await _loadAndPruneAll(nowUtc);
    final updated = allActive.where((r) {
      if (r.id != requestId) return true;
      if (senderId != null && r.senderId != senderId) return true;
      return false;
    }).toList();
    if (updated.length != allActive.length) {
      await _saveAll(updated);
    }
  }

  /// Membatalkan permintaan pending semu berdasarkan [receiverId].
  Future<void> cancelByReceiver(
    String receiverId, {
    String? senderId,
    DateTime? now,
  }) async {
    final nowUtc = (now ?? DateTime.now()).toUtc();
    final allActive = await _loadAndPruneAll(nowUtc);
    final updated = allActive.where((r) {
      if (r.receiverId != receiverId) return true;
      if (senderId != null && r.senderId != senderId) return true;
      return false;
    }).toList();
    if (updated.length != allActive.length) {
      await _saveAll(updated);
    }
  }

  /// Mengubah pending semu menjadi permintaan sungguhan ketika pemilik
  /// mengaktifkan verifikasi / membuka kontak sebelum kedaluwarsa 7 hari.
  /// Pending semu hanya dihapus sesudah [onPromote] berhasil.
  Future<ChatRequest?> promoteToReal({
    required String senderId,
    required String receiverId,
    required Future<ChatRequest> Function(ChatRequest pseudo) onPromote,
    DateTime? now,
  }) async {
    final nowUtc = (now ?? DateTime.now()).toUtc();
    final active = await listActive(senderId: senderId, now: nowUtc);
    final idx = active.indexWhere(
      (r) => r.receiverId == receiverId && r.isPending,
    );
    if (idx == -1) return null;

    final pseudo = active[idx];
    final real = await onPromote(pseudo);
    await cancelPseudoPending(pseudo.id, senderId: senderId, now: nowUtc);
    return real;
  }
}

final pseudoPendingRequestStoreProvider = Provider<PseudoPendingRequestStore>(
  (ref) => PseudoPendingRequestStore.instance,
);
