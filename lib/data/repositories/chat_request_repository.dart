import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logger/logger.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/services/session_visibility_gate.dart';
import '../models/chat_request_model.dart';
import '../models/group_invitation_model.dart';
import '../services/supabase_service.dart';
import 'block_repository.dart';
import '../../features/settings/providers/block_provider.dart';
import '../../features/auth/providers/auth_provider.dart';

/// Exception bertipe ketika pengguna sudah memiliki permintaan chat pending aktif
/// ke penerima yang sama.
class DuplicateChatRequestException implements Exception {
  final String message;

  const DuplicateChatRequestException([
    this.message =
        'Anda sudah mengirim permintaan chat sebelumnya. Tunggu persetujuan.',
  ]);

  @override
  String toString() => message;
}

/// Exception bertipe ketika kedua pengguna sudah memiliki relasi diterima / kontak.
class AlreadyContactException implements Exception {
  final String message;

  const AlreadyContactException([this.message = 'Sudah menjadi kontak']);

  @override
  String toString() => message;
}

class ChatRequestRepository {
  final SupabaseService _supabaseService;
  final BlockRepository _blockRepository;
  final Logger _log = Logger();

  ChatRequestRepository(this._supabaseService, this._blockRepository);

  SupabaseClient get _client => _supabaseService.client;

  /// Memeriksa apakah relasi chat dengan [otherUserId] sudah diterima:
  /// - `chat_requests` berstatus `accepted` dua arah,
  /// - kontak bilateral (`user_contacts` kedua arah), atau
  /// - peserta aktif pada room `normal` bersama.
  Future<bool> hasAcceptedRelation(String otherUserId) async {
    final currentUserId = _supabaseService.currentUserId;
    if (currentUserId == null ||
        currentUserId.isEmpty ||
        otherUserId.isEmpty ||
        currentUserId == otherUserId) {
      return false;
    }

    try {
      final rpcRes = await _client.rpc(
        'has_accepted_chat_relation',
        params: {'p_other_user_id': otherUserId},
      );
      if (rpcRes is bool) return rpcRes;
    } catch (e) {
      final msg = e.toString();
      final isMissingRpc =
          msg.contains('42883') ||
          msg.contains('PGRST202') ||
          msg.contains('Could not find the function');
      if (!isMissingRpc) {
        _log.w('ChatRequestRepository: has_accepted_chat_relation gagal: $e');
        return false;
      }
    }

    try {
      // Fallback bila migrasi 188 belum terpasang (hindari maybeSingle agar 2 baris accepted tidak false negatif)
      final acceptedRows = await _client
          .from('chat_requests')
          .select('id')
          .or(
            'and(sender_id.eq.$currentUserId,receiver_id.eq.$otherUserId),and(sender_id.eq.$otherUserId,receiver_id.eq.$currentUserId)',
          )
          .eq('status', 'accepted')
          .limit(1);
      if ((acceptedRows as List).isNotEmpty) return true;

      final myContact = await _client
          .from('user_contacts')
          .select('user_id')
          .eq('user_id', currentUserId)
          .eq('contact_user_id', otherUserId)
          .limit(1);
      final peerContact = await _client
          .from('user_contacts')
          .select('user_id')
          .eq('user_id', otherUserId)
          .eq('contact_user_id', currentUserId)
          .limit(1);
      if ((myContact as List).isNotEmpty && (peerContact as List).isNotEmpty) {
        return true;
      }

      final myNormalRooms = await _client
          .from('room_participants')
          .select('room_id, chat_rooms!inner(room_type)')
          .eq('profile_id', currentUserId)
          .isFilter('deleted_at', null)
          .eq('chat_rooms.room_type', 'normal');
      final roomIds = (myNormalRooms as List)
          .map((r) => r['room_id'] as String?)
          .whereType<String>()
          .toList();
      if (roomIds.isNotEmpty) {
        final shared = await _client
            .from('room_participants')
            .select('room_id')
            .inFilter('room_id', roomIds)
            .eq('profile_id', otherUserId)
            .isFilter('deleted_at', null)
            .limit(1);
        if ((shared as List).isNotEmpty) return true;
      }
      return false;
    } catch (e) {
      _log.w('ChatRequestRepository: fallback hasAcceptedRelation gagal: $e');
      return false;
    }
  }

  /// Kirim Permintaan Chat baru dengan keterangan undangan (min 10 karakter)
  Future<ChatRequest> sendChatRequest({
    required String receiverId,
    required String invitationNote,
    bool viaQrCode = false,
  }) async {
    final senderId = _supabaseService.currentUserId;
    if (senderId == null) throw Exception('User belum login');

    if (!viaQrCode && invitationNote.trim().length < 10) {
      throw Exception('Keterangan undangan wajib diisi minimal 10 karakter');
    }

    if (invitationNote.trim().isEmpty) {
      throw Exception('Keterangan undangan tidak boleh kosong');
    }

    // Lapis kedua: jangan pernah buat pending baru bila relasi sudah diterima
    if (await hasAcceptedRelation(receiverId)) {
      throw const AlreadyContactException();
    }

    // Cegah duplikasi permintaan pending aktif (< 7 hari) ke penerima yang sama
    if (await hasActiveOutgoingPending(receiverId)) {
      throw const DuplicateChatRequestException();
    }

    try {
      final response = await _client
          .from('chat_requests')
          .insert({
            'sender_id': senderId,
            'receiver_id': receiverId,
            'invitation_note': invitationNote.trim(),
            'status': 'pending',
            'via_qr_code': viaQrCode,
          })
          .select()
          .single();

      return ChatRequest.fromMap(response);
    } catch (e) {
      _log.e('ChatRequestRepository: sendChatRequest failed: $e');
      rethrow;
    }
  }

  /// Memeriksa apakah pengguna aktif sudah memiliki permintaan keluar berstatus
  /// pending (< 7 hari) ke [receiverId].
  Future<bool> hasActiveOutgoingPending(String receiverId) async {
    final senderId = _supabaseService.currentUserId;
    if (senderId == null) return false;

    final cutoffIso = DateTime.now()
        .toUtc()
        .subtract(ChatRequest.expiryDuration)
        .toIso8601String();
    final existing = await _client
        .from('chat_requests')
        .select('id')
        .eq('sender_id', senderId)
        .eq('receiver_id', receiverId)
        .eq('status', 'pending')
        .gte('created_at', cutoffIso)
        .limit(1);

    return (existing as List).isNotEmpty;
  }

  /// Ambil daftar Permintaan Chat Masuk yang masih 'pending'
  Future<List<ChatRequest>> fetchIncomingRequests() async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return [];

    try {
      final cutoffIso =
          DateTime.now().toUtc().subtract(ChatRequest.expiryDuration).toIso8601String();
      final response = await _client
          .from('chat_requests')
          .select()
          .eq('receiver_id', userId)
          .eq('status', 'pending')
          .gte('created_at', cutoffIso)
          .order('created_at', ascending: false);

      final rows = response as List<dynamic>;
      if (rows.isEmpty) return [];

      // Kumpulkan ID unik semua pengirim
      final senderIds = rows
          .map((r) => r['sender_id'] as String?)
          .whereType<String>()
          .toSet()
          .toList();

      Map<String, Map<String, dynamic>> profileMap = {};
      if (senderIds.isNotEmpty) {
        try {
          final profilesResp = await _client
              .from('public_profiles')
              .select('id, username, full_name, display_name, avatar_url')
              .inFilter('id', senderIds);
          for (final p in profilesResp) {
            profileMap[p['id'] as String] = p;
          }
        } catch (e) {
          _log.w('ChatRequestRepository: Gagal batch fetch profil pengirim: $e');
        }
      }

      return rows.map((r) {
        final map = Map<String, dynamic>.from(r as Map);
        final senderId = map['sender_id'] as String?;
        final profile = senderId != null ? profileMap[senderId] : null;

        // Sanitasi catatan undangan agar tidak pernah kosong di UI
        final note = (map['invitation_note'] as String?)?.trim() ?? '';
        if (note.isEmpty) {
          map['invitation_note'] = 'Ingin terhubung dan memulai obrolan dengan Anda.';
        }

        if (profile != null) {
          final username = (profile['display_name'] as String?)?.isNotEmpty == true
              ? profile['display_name']
              : (profile['full_name'] as String?)?.isNotEmpty == true
                  ? profile['full_name']
                  : profile['username'] ?? 'Pengguna Mekaar';
          map['sender_profile'] = {
            'username': username,
            'avatar_url': profile['avatar_url'],
          };
        } else {
          map['sender_profile'] = {
            'username': 'Pengguna Mekaar',
            'avatar_url': null,
          };
        }

        return ChatRequest.fromMap(map);
      }).where((r) => !r.isExpiredAt()).toList();
    } catch (e) {
      _log.e('ChatRequestRepository: fetchIncomingRequests failed: $e');
      rethrow;
    }
  }

  /// Ambil daftar Permintaan Chat Keluar yang masih 'pending' (< 7 hari)
  /// beserta profil penerima (`username` & `avatar_url`) dari `public_profiles`.
  Future<List<ChatRequest>> fetchOutgoingRequests() async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return [];

    try {
      final cutoffIso = DateTime.now()
          .toUtc()
          .subtract(ChatRequest.expiryDuration)
          .toIso8601String();
      final response = await _client
          .from('chat_requests')
          .select()
          .eq('sender_id', userId)
          .eq('status', 'pending')
          .gte('created_at', cutoffIso)
          .order('created_at', ascending: false);

      final rows = response as List<dynamic>;
      if (rows.isEmpty) return [];

      final receiverIds = rows
          .map((r) => r['receiver_id'] as String?)
          .whereType<String>()
          .toSet()
          .toList();

      final profileMap = <String, Map<String, dynamic>>{};
      if (receiverIds.isNotEmpty) {
        final profilesResp = await _client
            .from('public_profiles')
            .select('id, username, avatar_url')
            .inFilter('id', receiverIds);
        for (final p in profilesResp) {
          profileMap[p['id'] as String] = p;
        }
      }

      return rows.map((r) {
        final map = Map<String, dynamic>.from(r as Map);
        final receiverId = map['receiver_id'] as String?;
        final profile = receiverId != null ? profileMap[receiverId] : null;

        final note = (map['invitation_note'] as String?)?.trim() ?? '';
        if (note.isEmpty) {
          map['invitation_note'] =
              'Ingin terhubung dan memulai obrolan dengan Anda.';
        }

        if (profile != null) {
          final username = (profile['username'] as String?)?.trim();
          map['receiver_profile'] = {
            'username': (username != null && username.isNotEmpty)
                ? username
                : 'Pengguna Mekaar',
            'avatar_url': profile['avatar_url'],
          };
        } else {
          map['receiver_profile'] = {
            'username': 'Pengguna Mekaar',
            'avatar_url': null,
          };
        }

        return ChatRequest.fromMap(map);
      }).where((r) => !r.isExpiredAt()).toList();
    } catch (e) {
      _log.e('ChatRequestRepository: fetchOutgoingRequests failed: $e');
      rethrow;
    }
  }

  /// Stream count permintaan chat pending untuk badge tab
  Stream<int> streamPendingRequestsCount() {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return Stream.value(0);

    return _client
        .from('chat_requests')
        .stream(primaryKey: ['id'])
        .eq('receiver_id', userId)
        .map(
          (records) => records.where((r) {
            if (r['status'] != 'pending') return false;
            final createdRaw = r['created_at']?.toString();
            final createdAt = createdRaw != null ? DateTime.tryParse(createdRaw) : null;
            if (createdAt == null) return false;
            return createdAt
                .toUtc()
                .add(ChatRequest.expiryDuration)
                .isAfter(DateTime.now().toUtc());
          }).length,
        );
  }

  /// Membatalkan permintaan chat keluar yang masih pending
  Future<void> cancelOutgoingRequest(String requestId) async {
    try {
      await _client
          .from('chat_requests')
          .delete()
          .eq('id', requestId)
          .eq('status', 'pending');
    } catch (e) {
      _log.e('ChatRequestRepository: cancelOutgoingRequest failed: $e');
      rethrow;
    }
  }

  /// Setujui Permintaan Chat secara bilateral via RPC SECURITY DEFINER.
  /// Fallback aman bila migrasi 178 belum diterapkan di server (hanya menulis
  /// baris milik receiver agar tidak ditolak RLS).
  Future<void> acceptRequest(String requestId) async {
    try {
      try {
        await _client.rpc(
          'accept_chat_request_bilateral',
          params: {'p_request_id': requestId},
        );
        return;
      } catch (e) {
        final msg = e.toString();
        final isMissingRpc = msg.contains('42883') ||
            msg.contains('PGRST202') ||
            msg.contains('Could not find the function');
        if (!isMissingRpc) rethrow;
      }

      final response = await _client
          .from('chat_requests')
          .update({
            'status': 'accepted',
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          })
          .eq('id', requestId)
          .select('sender_id, receiver_id')
          .maybeSingle();

      if (response != null) {
        final senderId = response['sender_id'] as String?;
        final receiverId = response['receiver_id'] as String?;
        if (senderId != null &&
            receiverId != null &&
            senderId != receiverId) {
          final now = DateTime.now().toUtc().toIso8601String();
          // Fallback pra-migrasi 178: hanya tulis baris milik receiver agar
          // patuh RLS `auth.uid() = user_id` dan log jika tetap gagal.
          try {
            await _client.from('user_contacts').upsert(
              {
                'user_id': receiverId,
                'contact_user_id': senderId,
                'updated_at': now,
              },
              onConflict: 'user_id,contact_user_id',
            );
          } catch (e) {
            _log.w(
              'ChatRequestRepository: fallback upsert user_contacts gagal: $e',
            );
          }
        }
      }
    } catch (e) {
      _log.e('ChatRequestRepository: acceptRequest failed: $e');
      rethrow;
    }
  }

  /// Opsi 1: Tolak Permintaan Chat saja (saat ragu)
  Future<void> rejectRequest(String requestId) async {
    try {
      await _client.from('chat_requests').update({
        'status': 'rejected',
        'updated_at': DateTime.now().toIso8601String(),
      }).eq('id', requestId);
    } catch (e) {
      _log.e('ChatRequestRepository: rejectRequest failed: $e');
      rethrow;
    }
  }

  /// Opsi 2: Tolak & Blokir Pengundang sekaligus (saat yakin/terganggu)
  Future<void> rejectAndBlockRequest(String requestId, String senderId) async {
    try {
      await rejectRequest(requestId);
      await _blockRepository.blockUser(senderId);
      _log.i('ChatRequestRepository: rejected & blocked sender $senderId');
    } catch (e) {
      _log.e('ChatRequestRepository: rejectAndBlockRequest failed: $e');
      rethrow;
    }
  }

  /// Cek apakah relasi chat antara 2 pengguna sudah disetujui
  Future<bool> isChatApproved(String otherUserId) async {
    final currentUserId = _supabaseService.currentUserId;
    if (currentUserId == null) return false;

    try {
      // 1. Cek relasi yang sudah diterima (tanpa maybeSingle agar 2 baris accepted aman)
      if (await hasAcceptedRelation(otherUserId)) return true;

      // 2. Belum ada relasi diterima — cek mode proteksi target user
      final profileResponse = await _client
          .from('public_profiles')
          .select('chat_invitation_mode')
          .eq('id', otherUserId)
          .maybeSingle();

      final mode =
          profileResponse?['chat_invitation_mode'] as String? ??
          'approved_only';
      return mode == 'everyone';
    } catch (_) {
      return false; // Safe-fail: tolak akses saat error
    }
  }

  /// Ambil daftar undangan grup pending milik pengguna saat ini via RPC.
  Future<List<GroupInvitation>> fetchPendingGroupInvitations() async {
    final currentUserId = _supabaseService.currentUserId;
    if (currentUserId == null || currentUserId.isEmpty) return const [];
    final res = await _client.rpc('get_my_pending_group_invitations');
    if (res is! List) return const [];
    return res
        .whereType<Map>()
        .map((row) => GroupInvitation.fromJson(Map<String, dynamic>.from(row)))
        .toList(growable: false);
  }

  /// Terima undangan grup pending; mengembalikan `room_id`.
  Future<String> acceptGroupInvitation(String invitationId) async {
    final res = await _client.rpc(
      'accept_group_invitation',
      params: {'p_invitation_id': invitationId},
    );
    return res as String;
  }

  /// Tolak undangan grup pending tanpa meninggalkan jejak ke pengundang.
  Future<void> rejectGroupInvitation(String invitationId) async {
    await _client.rpc(
      'reject_group_invitation',
      params: {'p_invitation_id': invitationId},
    );
  }
}

final chatRequestRepositoryProvider = Provider<ChatRequestRepository>((ref) {
  final supabaseService = ref.watch(supabaseServiceProvider);
  final blockRepository = ref.watch(blockRepositoryProvider);
  return ChatRequestRepository(supabaseService, blockRepository);
});

/// Daftar undangan grup pending aktif (belum kedaluwarsa) milik pengguna sesi ini.
/// Menggunakan `autoDispose` dan memantau `authProvider.user?.id` agar pergantian
/// akun tidak menahan cache undangan milik akun sebelumnya. Error dari server
/// diteruskan ke pemanggil (tidak disamarkan sebagai daftar kosong).
final pendingGroupInvitationsProvider =
    FutureProvider.autoDispose<List<GroupInvitation>>((ref) async {
      final repo = ref.watch(chatRequestRepositoryProvider);
      ref.watch(authProvider.select((s) => s.user?.id));
      final nowUtc = DateTime.now().toUtc();
      final items = await repo.fetchPendingGroupInvitations();
      return items
          .where((inv) => !inv.isExpiredAt(nowUtc))
          .toList(growable: false);
    });

/// Hitungan gabungan generik untuk banner daftar chat:
/// permintaan chat 1:1 pending yang terlihat sesi + undangan grup pending yang
/// terlihat sesi (Master / Guest / Duress).
/// Saat `pendingGroupInvitationsProvider` error, kontribusi grup menjadi `0`
/// (tanpa menahan nilai basi dan tanpa crash) sementara hitungan 1:1 tetap tampil.
final pendingRequestsCountStreamProvider = StreamProvider.autoDispose<int>((ref) {
  final repo = ref.watch(chatRequestRepositoryProvider);
  final gate = ref.watch(sessionVisibilityGateProvider);
  ref.watch(authProvider.select((s) => s.user?.id));
  if (gate.isDuress) {
    return Stream.value(0);
  }

  final visibleGroupCount = ref.watch(
    pendingGroupInvitationsProvider.select((asyncVal) {
      if (asyncVal.hasError) return 0;
      final items = asyncVal.valueOrNull;
      if (items == null || items.isEmpty) return 0;
      return gate.filterGroupInvitations(items).length;
    }),
  );

  return repo.streamPendingRequestsCount().asyncMap((directCount) async {
    int visibleDirectCount = directCount;
    if (gate.isGuest) {
      try {
        final incoming = await repo.fetchIncomingRequests();
        visibleDirectCount = gate.filterChatRequests(incoming).length;
      } catch (_) {
        visibleDirectCount = 0;
      }
    }
    return visibleDirectCount + visibleGroupCount;
  });
});
