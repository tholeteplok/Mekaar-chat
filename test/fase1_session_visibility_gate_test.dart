import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/models/chat_request_model.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/models/guardian_model.dart';
import 'package:mekaar_chat/data/models/trip_model.dart';

void main() {
  final now = DateTime.parse('2026-12-15T10:00:00Z');

  group('Tugas 1 — SessionVisibilityGate', () {
    const guestGate = SessionVisibilityGate(
      isGuest: true,
      isDuress: false,
      vaultedUserIds: {'user-vault'},
      vaultedRoomIds: {'room-vault'},
    );
    const masterGate = SessionVisibilityGate(
      isGuest: false,
      isDuress: false,
      vaultedUserIds: {'user-vault'},
      vaultedRoomIds: {'room-vault'},
    );
    const duressGate = SessionVisibilityGate(
      isGuest: true,
      isDuress: true,
      vaultedUserIds: {'user-vault'},
      vaultedRoomIds: {'room-vault'},
    );

    test('menyaring kontak isVaulted dan tersembunyi di guest, penuh di master, kosong di duress', () {
      final contacts = [
        ContactItem(
          id: 'c1',
          contactUserId: 'user-normal',
          username: 'andi',
          isVaulted: false,
          createdAt: now,
        ),
        ContactItem(
          id: 'c2',
          contactUserId: 'user-vault-flag',
          username: 'rahasia',
          isVaulted: true,
          createdAt: now,
        ),
        ContactItem(
          id: 'c3',
          contactUserId: 'user-vault',
          username: 'tersembunyi',
          isVaulted: false,
          createdAt: now,
        ),
      ];

      expect(
        guestGate.filterContacts(contacts).map((c) => c.contactUserId).toList(),
        ['user-normal'],
      );
      expect(masterGate.filterContacts(contacts), hasLength(3));
      expect(duressGate.filterContacts(contacts), isEmpty);
    });

    test('menyaring room, guardian, SOS, permintaan chat, trip, dan penerima di guest', () {
      final rooms = [
        {'id': 'room-normal', 'otherUserId': 'user-normal', 'isGroup': false},
        {'id': 'room-vault', 'otherUserId': 'user-normal', 'isGroup': false},
        {'id': 'room-by-user', 'otherUserId': 'user-vault', 'isGroup': false},
        {'id': 'group-1', 'otherUserId': '', 'isGroup': true},
      ];
      expect(
        guestGate.filterRooms(rooms).map((r) => r['id']).toList(),
        ['room-normal', 'group-1'],
      );

      final guardians = [
        Guardian(
          id: 'g1',
          ownerId: 'me',
          guardianId: 'user-normal',
          name: 'Andi',
          email: 'andi@example.com',
          permissions: const {'gps': true},
          storageOption: 'stream_only',
          status: 'active',
          createdAt: now,
          updatedAt: now,
        ),
        Guardian(
          id: 'g2',
          ownerId: 'me',
          guardianId: 'user-vault',
          name: 'Vault',
          email: 'vault@example.com',
          permissions: const {'gps': true},
          storageOption: 'stream_only',
          status: 'active',
          createdAt: now,
          updatedAt: now,
        ),
      ];
      expect(
        guestGate.filterGuardians(guardians, currentUserId: 'me').map((g) => g.id).toList(),
        ['g1'],
      );

      final sosSessions = [
        {'id': 's1', 'user_id': 'user-normal', 'user_name': 'Andi'},
        {'id': 's2', 'user_id': 'user-vault', 'user_name': 'Vault'},
      ];
      expect(
        guestGate.filterSosSessions(sosSessions).map((s) => s['id']).toList(),
        ['s1'],
      );

      final requests = [
        ChatRequest(
          id: 'req-1',
          senderId: 'user-normal',
          receiverId: 'me',
          invitationNote: '',
          status: 'pending',
          createdAt: now,
          updatedAt: now,
        ),
        ChatRequest(
          id: 'req-2',
          senderId: 'user-vault',
          receiverId: 'me',
          invitationNote: '',
          status: 'pending',
          createdAt: now,
          updatedAt: now,
        ),
      ];
      expect(
        guestGate.filterChatRequests(requests).map((r) => r.id).toList(),
        ['req-1'],
      );

      final vaultOnlyTrip = UserTrip(
        id: 't1',
        userId: 'me',
        title: 'Pulang',
        originLabel: 'Kantor',
        destinationZone: const TripZone(label: 'Rumah', latitude: 0, longitude: 0),
        guardians: const [
          TripGuardianPermission(id: 'tg1', guardianId: 'user-vault'),
        ],
        createdAt: now,
      );
      final visibleTrip = UserTrip(
        id: 't2',
        userId: 'me',
        title: 'Kantor',
        originLabel: 'Rumah',
        destinationZone: const TripZone(label: 'Kantor', latitude: 0, longitude: 0),
        guardians: const [
          TripGuardianPermission(id: 'tg2', guardianId: 'user-normal'),
        ],
        createdAt: now,
      );
      expect(guestGate.isTripVisibleInSession(vaultOnlyTrip), isFalse);
      expect(guestGate.isTripVisibleInSession(visibleTrip), isTrue);
      expect(masterGate.isTripVisibleInSession(vaultOnlyTrip), isTrue);

      expect(
        guestGate.filterRecipientIds(['user-normal', 'user-vault']),
        ['user-normal'],
      );
    });
  });
}
