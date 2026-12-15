import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logger/logger.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../data/models/chat_request_model.dart';
import '../../data/repositories/chat_request_repository.dart';
import '../../features/auth/providers/auth_provider.dart';
import 'pseudo_pending_request_store.dart';
import 'session_visibility_gate.dart';

typedef HasActiveRealOutgoingPendingFn = Future<bool> Function(String receiverId);
typedef SendRealChatRequestFn = Future<ChatRequest> Function({
  required String receiverId,
  required String invitationNote,
  bool viaQrCode,
  bool forcePending,
});

/// Layanan koordinasi bersama antara permintaan chat sungguhan dan pending semu:
/// - Pemeriksaan duplikasi lintas jenis sebelum membuat pending baru (dialog/QR).
/// - Promosi pending semu menjadi pending sungguhan di sesi Master saat kontak
///   ditampilkan kembali dari vault atau saat layar Permintaan Chat dibuka.
class ChatRequestCoordinationService {
  final SessionVisibilityGate _gate;
  final PseudoPendingRequestStore _pseudoStore;
  final String? _currentUserId;
  final HasActiveRealOutgoingPendingFn _hasActiveRealOutgoingPending;
  final SendRealChatRequestFn _sendRealChatRequest;
  final Logger _log = Logger();

  ChatRequestCoordinationService({
    required SessionVisibilityGate gate,
    required PseudoPendingRequestStore pseudoStore,
    required String? currentUserId,
    required HasActiveRealOutgoingPendingFn hasActiveRealOutgoingPending,
    required SendRealChatRequestFn sendRealChatRequest,
  }) : _gate = gate,
       _pseudoStore = pseudoStore,
       _currentUserId = currentUserId,
       _hasActiveRealOutgoingPending = hasActiveRealOutgoingPending,
       _sendRealChatRequest = sendRealChatRequest;

  factory ChatRequestCoordinationService.fromRepository({
    required SessionVisibilityGate gate,
    required PseudoPendingRequestStore pseudoStore,
    required String? currentUserId,
    required ChatRequestRepository repository,
  }) {
    return ChatRequestCoordinationService(
      gate: gate,
      pseudoStore: pseudoStore,
      currentUserId: currentUserId,
      hasActiveRealOutgoingPending: repository.hasActiveOutgoingPending,
      sendRealChatRequest: repository.sendChatRequest,
    );
  }

  /// Mengidentifikasi apakah [error] merupakan kegagalan duplikasi permintaan pending.
  static bool isDuplicateError(Object error) {
    if (error is DuplicateChatRequestException) return true;
    if (error is PostgrestException && error.code == '23505') return true;
    final msg = error.toString();
    return msg.contains(PseudoPendingRequestStore.duplicatePendingError);
  }

  /// Mengirim permintaan obrolan baru (pending sungguhan atau pending semu)
  /// dengan pemeriksaan duplikasi lintas jenis terlebih dahulu.
  Future<ChatRequest> sendOrCreatePendingRequest({
    required String receiverId,
    required String invitationNote,
    required String receiverUsername,
    String? receiverAvatarUrl,
    bool viaQrCode = false,
    DateTime? now,
  }) async {
    final senderId = _currentUserId;
    if (senderId == null || senderId.isEmpty) {
      throw Exception('User belum login');
    }

    final trimmedNote = invitationNote.trim();
    if (!viaQrCode && trimmedNote.length < 10) {
      throw Exception('Keterangan undangan wajib diisi minimal 10 karakter');
    }
    if (trimmedNote.isEmpty) {
      throw Exception('Keterangan undangan tidak boleh kosong');
    }

    // 1. Cek duplikasi pada pending semu aktif milik akun ini
    if (await _pseudoStore.hasActivePendingFor(
      receiverId,
      senderId: senderId,
      now: now,
    )) {
      throw const DuplicateChatRequestException();
    }

    // 2. Cek duplikasi pada pending sungguhan aktif di server
    if (await _hasActiveRealOutgoingPending(receiverId)) {
      throw const DuplicateChatRequestException();
    }

    // 3. Buat pending semu untuk kontak tersembunyi di sesi Guest,
    //    atau permintaan sungguhan untuk target lainnya.
    if (_gate.isUserHiddenInSession(receiverId)) {
      return _pseudoStore.createPseudoPending(
        senderId: senderId,
        receiverId: receiverId,
        invitationNote: trimmedNote,
        viaQrCode: viaQrCode,
        receiverUsername: receiverUsername,
        receiverAvatarUrl: receiverAvatarUrl,
        now: now,
      );
    }

    return _sendRealChatRequest(
      receiverId: receiverId,
      invitationNote: trimmedNote,
      viaQrCode: viaQrCode,
      forcePending: false,
    );
  }

  /// Mempromosikan pending semu aktif milik akun aktif yang kontaknya sudah tidak
  /// lagi berstatus vault menurut [_gate]. Hanya berjalan pada sesi Master.
  Future<List<ChatRequest>> promoteEligiblePseudoRequests({
    String? onlyReceiverId,
    DateTime? now,
  }) async {
    if (_gate.isGuest || _gate.isDuress) return const <ChatRequest>[];
    final senderId = _currentUserId;
    if (senderId == null || senderId.isEmpty) return const <ChatRequest>[];

    final active = await _pseudoStore.listActive(senderId: senderId, now: now);
    final candidates = active.where((req) {
      if (!req.isPending) return false;
      if (onlyReceiverId != null && req.receiverId != onlyReceiverId) {
        return false;
      }
      return !_gate.isUserVaulted(req.receiverId);
    }).toList();

    final promoted = <ChatRequest>[];
    for (final candidate in candidates) {
      try {
        final real = await _pseudoStore.promoteToReal(
          senderId: senderId,
          receiverId: candidate.receiverId,
          now: now,
          onPromote: (pseudo) async {
            if (await _hasActiveRealOutgoingPending(pseudo.receiverId)) {
              return pseudo;
            }
            try {
              return await _sendRealChatRequest(
                receiverId: pseudo.receiverId,
                invitationNote: pseudo.invitationNote,
                viaQrCode: pseudo.viaQrCode,
                forcePending: true,
              );
            } catch (e) {
              if (isDuplicateError(e)) {
                return pseudo;
              }
              rethrow;
            }
          },
        );
        if (real != null && !real.isPseudo) {
          promoted.add(real);
        }
      } catch (e) {
        _log.w(
          'ChatRequestCoordinationService: gagal mempromosikan pending semu ke ${candidate.receiverId}: $e',
        );
      }
    }
    return promoted;
  }
}

final chatRequestCoordinationServiceProvider =
    Provider<ChatRequestCoordinationService>((ref) {
      final gate = ref.watch(sessionVisibilityGateProvider);
      final pseudoStore = ref.watch(pseudoPendingRequestStoreProvider);
      final authUserId = ref.watch(authProvider).user?.id;
      final supabaseUserId = ref.watch(supabaseServiceProvider).currentUserId;
      final repository = ref.watch(chatRequestRepositoryProvider);
      return ChatRequestCoordinationService.fromRepository(
        gate: gate,
        pseudoStore: pseudoStore,
        currentUserId: authUserId ?? supabaseUserId,
        repository: repository,
      );
    });
