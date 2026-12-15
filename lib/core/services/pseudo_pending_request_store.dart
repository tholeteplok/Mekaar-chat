import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../data/models/chat_request_model.dart';

/// Penyimpanan lokal persisten untuk permintaan obrolan pending semu pada sesi Guest
/// ketika pengguna menambah/memindai akun yang sebenarnya sudah menjadi kontak vault.
///
/// Tampilan, pesan duplikasi, pembatalan, dan kedaluwarsa 7 hari dibuat identik
/// dengan permintaan pending sungguhan di [ChatRequestRepository].
class PseudoPendingRequestStore {
  static const String prefKey = 'guest_pseudo_pending_chat_requests_v1';
  static const Duration expiryDuration = Duration(days: 7);
  static const String duplicatePendingError =
      'Anda sudah mengirim permintaan chat sebelumnya. Tunggu persetujuan.';

  static final PseudoPendingRequestStore instance = PseudoPendingRequestStore();

  final Future<SharedPreferences> Function()? _prefsProvider;

  PseudoPendingRequestStore({
    Future<SharedPreferences> Function()? prefsProvider,
  }) : _prefsProvider = prefsProvider;

  Future<SharedPreferences> _getPrefs() {
    final provider = _prefsProvider;
    return provider != null ? provider() : SharedPreferences.getInstance();
  }

  bool _isExpired(ChatRequest req, DateTime nowUtc) {
    final expiresAt = req.createdAt.toUtc().add(expiryDuration);
    return !expiresAt.isAfter(nowUtc);
  }

  /// Mengambil daftar pending semu yang masih aktif (< 7 hari) dan memangkas yang kedaluwarsa.
  Future<List<ChatRequest>> listActive({DateTime? now}) async {
    final nowUtc = (now ?? DateTime.now()).toUtc();
    final prefs = await _getPrefs();
    final raw = prefs.getString(prefKey);
    if (raw == null || raw.isEmpty) return const <ChatRequest>[];

    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <ChatRequest>[];
      final all = decoded
          .whereType<Map>()
          .map((m) => ChatRequest.fromMap(Map<String, dynamic>.from(m)))
          .toList();
      final active = all.where((r) => !_isExpired(r, nowUtc)).toList();
      if (active.length != all.length) {
        await _saveList(prefs, active);
      }
      return active;
    } catch (_) {
      return const <ChatRequest>[];
    }
  }

  Future<void> _saveList(
    SharedPreferences prefs,
    List<ChatRequest> requests,
  ) async {
    await prefs.setString(
      prefKey,
      jsonEncode(requests.map((r) => r.toMap()).toList()),
    );
  }

  Future<bool> hasActivePendingFor(
    String receiverId, {
    DateTime? now,
  }) async {
    final active = await listActive(now: now);
    return active.any((r) => r.receiverId == receiverId && r.isPending);
  }

  /// Membuat permintaan pending semu yang persisten.
  /// Melempar pesan duplikasi yang sama dengan [ChatRequestRepository.sendChatRequest]
  /// jika sudah ada pending semu aktif untuk [receiverId].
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
    final active = await listActive(now: nowUtc);
    final hasDuplicate = active.any(
      (r) => r.receiverId == receiverId && r.isPending,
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
      senderUsername: receiverUsername,
      senderAvatarUrl: receiverAvatarUrl,
    );

    final prefs = await _getPrefs();
    await _saveList(prefs, [...active, request]);
    return request;
  }

  /// Membatalkan satu permintaan pending semu berdasarkan [requestId].
  Future<void> cancelPseudoPending(String requestId) async {
    final prefs = await _getPrefs();
    final active = await listActive();
    final updated = active.where((r) => r.id != requestId).toList();
    await _saveList(prefs, updated);
  }

  /// Membatalkan permintaan pending semu berdasarkan [receiverId].
  Future<void> cancelByReceiver(String receiverId) async {
    final prefs = await _getPrefs();
    final active = await listActive();
    final updated = active.where((r) => r.receiverId != receiverId).toList();
    await _saveList(prefs, updated);
  }

  /// Mengubah pending semu menjadi permintaan sungguhan ketika pemilik
  /// mengaktifkan verifikasi / membuka kontak sebelum kedaluwarsa 7 hari.
  Future<ChatRequest?> promoteToReal({
    required String receiverId,
    required Future<ChatRequest> Function(ChatRequest pseudo) onPromote,
    DateTime? now,
  }) async {
    final active = await listActive(now: now);
    final idx = active.indexWhere(
      (r) => r.receiverId == receiverId && r.isPending,
    );
    if (idx == -1) return null;

    final pseudo = active[idx];
    final real = await onPromote(pseudo);
    await cancelPseudoPending(pseudo.id);
    return real;
  }
}
