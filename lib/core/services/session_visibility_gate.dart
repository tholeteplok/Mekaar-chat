import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/chat_request_model.dart';
import '../../data/models/contact_model.dart';
import '../../data/models/group_invitation_model.dart';
import '../../data/models/guardian_model.dart';
import '../../data/models/trip_model.dart';
import '../../data/repositories/contact_repository.dart';
import '../../features/auth/providers/auth_provider.dart';
import '../../features/chat/providers/chat_provider.dart';
import '../../features/chat/providers/private_vault_provider.dart';

/// Satu gerbang penyaringan bersama untuk seluruh permukaan yang mendaftar
/// kontak, obrolan, guardian, SOS, permintaan chat, dan trip pada sesi aktif.
class SessionVisibilityGate {
  final bool isGuest;
  final bool isDuress;
  final Set<String> vaultedUserIds;
  final Set<String> vaultedRoomIds;

  const SessionVisibilityGate({
    required this.isGuest,
    required this.isDuress,
    required this.vaultedUserIds,
    required this.vaultedRoomIds,
  });

  /// Mengembalikan true bila [userId] masih berstatus kontak vault/tersembunyi
  /// terlepas dari sesi aktif (dipakai gerbang promosi di sesi Master).
  bool isUserVaulted(String? userId) {
    if (userId == null) return false;
    final trimmed = userId.trim();
    if (trimmed.isEmpty) return false;
    return vaultedUserIds.contains(trimmed);
  }

  /// Mengembalikan true bila [userId] tidak boleh tampil pada sesi aktif.
  bool isUserHiddenInSession(String? userId) {
    if (isDuress) return true;
    if (!isGuest) return false;
    if (userId == null) return false;
    final trimmed = userId.trim();
    if (trimmed.isEmpty) return false;
    return vaultedUserIds.contains(trimmed);
  }

  /// Mengembalikan true bila ruang obrolan tidak boleh tampil pada sesi aktif.
  bool isRoomHiddenInSession({
    required String? roomId,
    String? otherUserId,
    bool isGroup = false,
  }) {
    if (isDuress) return true;
    if (!isGuest) return false;
    if (roomId != null) {
      final trimmedRoom = roomId.trim();
      if (trimmedRoom.isNotEmpty && vaultedRoomIds.contains(trimmedRoom)) {
        return true;
      }
    }
    if (!isGroup && isUserHiddenInSession(otherUserId)) {
      return true;
    }
    return false;
  }

  /// Menyaring daftar kontak pada sesi aktif (`isVaulted` atau tersembunyi lokal).
  List<ContactItem> filterContacts(Iterable<ContactItem> contacts) {
    if (isDuress) return const <ContactItem>[];
    if (!isGuest) return contacts.toList(growable: false);
    return contacts
        .where(
          (c) => !c.isVaulted && !isUserHiddenInSession(c.contactUserId),
        )
        .toList(growable: false);
  }

  /// Menyaring daftar ruang obrolan pada sesi aktif.
  List<Map<String, dynamic>> filterRooms(
    Iterable<Map<String, dynamic>> rooms,
  ) {
    if (isDuress) return const <Map<String, dynamic>>[];
    if (!isGuest) return rooms.toList(growable: false);
    return rooms
        .where(
          (r) => !isRoomHiddenInSession(
            roomId: (r['id'] ?? r['room_id']) as String?,
            otherUserId: (r['otherUserId'] ?? r['other_user_id']) as String?,
            isGroup: (r['isGroup'] ?? r['is_group']) == true,
          ),
        )
        .toList(growable: false);
  }

  /// Menyaring daftar guardian pada sesi aktif.
  List<Guardian> filterGuardians(
    Iterable<Guardian> guardians, {
    String? currentUserId,
  }) {
    if (isDuress) return const <Guardian>[];
    if (!isGuest) return guardians.toList(growable: false);
    return guardians.where((g) {
      if (isUserHiddenInSession(g.guardianId) ||
          isUserHiddenInSession(g.ownerId)) {
        return false;
      }
      if (currentUserId != null && currentUserId.isNotEmpty) {
        final peerId =
            g.guardianId == currentUserId ? g.ownerId : g.guardianId;
        if (isUserHiddenInSession(peerId)) {
          return false;
        }
      }
      return true;
    }).toList(growable: false);
  }

  /// Menyaring daftar sesi SOS aktif dari orang yang dijaga pada sesi aktif.
  List<Map<String, dynamic>> filterSosSessions(
    Iterable<Map<String, dynamic>> sessions,
  ) {
    if (isDuress) return const <Map<String, dynamic>>[];
    if (!isGuest) return sessions.toList(growable: false);
    return sessions
        .where((s) => !isUserHiddenInSession(s['user_id'] as String?))
        .toList(growable: false);
  }

  /// Menyaring permintaan obrolan dari/ke kontak vault pada sesi aktif.
  List<ChatRequest> filterChatRequests(Iterable<ChatRequest> requests) {
    if (isDuress) return const <ChatRequest>[];
    if (!isGuest) return requests.toList(growable: false);
    return requests
        .where(
          (r) =>
              !isUserHiddenInSession(r.senderId) &&
              !isUserHiddenInSession(r.receiverId),
        )
        .toList(growable: false);
  }

  /// Menyaring undangan grup dari pengundang vault atau untuk ruang grup
  /// yang disembunyikan pada sesi aktif.
  List<GroupInvitation> filterGroupInvitations(
    Iterable<GroupInvitation> invitations,
  ) {
    if (isDuress) return const <GroupInvitation>[];
    if (!isGuest) return invitations.toList(growable: false);
    return invitations
        .where(
          (inv) =>
              !isUserHiddenInSession(inv.inviterId) &&
              !isRoomHiddenInSession(roomId: inv.roomId, isGroup: true),
        )
        .toList(growable: false);
  }

  /// Menentukan apakah kartu trip aktif boleh tampil pada sesi aktif.
  /// Trip yang hanya ditujukan ke guardian vault tidak ditampilkan di guest.
  bool isTripVisibleInSession(UserTrip trip) {
    if (isDuress) return false;
    if (!isGuest) return true;
    if (trip.guardians.isEmpty) return true;
    return trip.guardians.any((g) => !isUserHiddenInSession(g.guardianId));
  }

  /// Menyaring ID penerima (mis. mutasi trip/guardian) agar hanya menjangkau
  /// kontak terlihat di sesi aktif.
  List<String> filterRecipientIds(Iterable<String> userIds) {
    if (isDuress) return const <String>[];
    if (!isGuest) return userIds.toList(growable: false);
    return userIds
        .where((id) => !isUserHiddenInSession(id))
        .toList(growable: false);
  }
}

/// Provider tunggal gerbang visibilitas sesi aktif (Master / Guest).
final sessionVisibilityGateProvider = Provider<SessionVisibilityGate>((ref) {
  final authState = ref.watch(authProvider);
  final isGuest = authState.isGuestActive;

  final contacts =
      ref.watch(userContactsProvider.select((a) => a.valueOrNull)) ??
      const <ContactItem>[];
  final hiddenUsers = ref.watch(hiddenContactUserIdsProvider);
  final cloakedUsers = ref.watch(cloakedContactUserIdsProvider);
  final hiddenRooms = ref.watch(hiddenRoomIdsProvider);
  final cloakedRooms = ref.watch(cloakedRoomIdsProvider);
  final rooms =
      ref.watch(chatRoomsProvider.select((a) => a.valueOrNull)) ??
      const <Map<String, dynamic>>[];

  final vaultedUserIds = <String>{
    for (final c in contacts)
      if (c.isVaulted && c.contactUserId.isNotEmpty) c.contactUserId,
    ...hiddenUsers,
    if (isGuest) ...cloakedUsers,
  };

  final vaultedRoomIds = <String>{
    ...hiddenRooms,
    if (isGuest) ...cloakedRooms,
    for (final r in rooms)
      if (r['isGroup'] != true &&
          vaultedUserIds.contains((r['otherUserId'] ?? '') as String) &&
          ((r['id'] ?? '') as String).isNotEmpty)
        r['id'] as String,
  };

  return SessionVisibilityGate(
    isGuest: isGuest,
    isDuress: false,
    vaultedUserIds: vaultedUserIds,
    vaultedRoomIds: vaultedRoomIds,
  );
});
