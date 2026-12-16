import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/models/chat_request_model.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/models/guardian_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/models/saved_place_model.dart';
import 'package:mekaar_chat/data/models/trip_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/repositories/guardian_repository.dart';
import 'package:mekaar_chat/data/repositories/sos_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/screens/chat_requests_screen.dart';
import 'package:mekaar_chat/features/chat/widgets/add_group_members_sheet.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_forward_sheet.dart';
import 'package:mekaar_chat/features/guardian/providers/guardian_provider.dart';
import 'package:mekaar_chat/features/guardian/screens/add_guardian_screen.dart';
import 'package:mekaar_chat/features/guardian/screens/guardian_tracking_screen.dart';
import 'package:mekaar_chat/features/guardian/widgets/active_trip_card.dart';
import 'package:mekaar_chat/features/guardian/widgets/guardian_sos_alert_banner.dart';
import 'package:mekaar_chat/features/guardian/widgets/quick_trip_sheet.dart';
import 'package:mekaar_chat/features/settings/providers/trip_provider.dart';
import 'package:mekaar_chat/features/sos/providers/sos_provider.dart';
import 'package:mekaar_chat/features/sos/screens/sos_drill_screen.dart';

class _StubGuardianNotifier extends GuardiansNotifier {
  final List<Guardian> _initial;
  _StubGuardianNotifier(this._initial, Ref ref)
      : super(GuardianRepository(SupabaseService()), ref) {
    state = _initial;
  }

  @override
  Future<void> refreshGuardians() async {}
}

class _StubContactsNotifier extends ContactsNotifier {
  final List<ContactItem> _initial;
  _StubContactsNotifier(this._initial, Ref ref)
      : super(ContactRepository(SupabaseService()), ref) {
    state = AsyncValue.data(_initial);
  }

  @override
  Future<void> refreshContacts({bool forceLoading = false}) async {}
}

class _StubSosRepository extends SOSRepository {
  final List<Map<String, dynamic>> sessions;
  final List<String> fetchedPingSessionIds = [];

  _StubSosRepository(this.sessions) : super(SupabaseService());

  @override
  Future<List<Map<String, dynamic>>> getActiveSessionsForMe() async => sessions;

  @override
  Future<Map<String, dynamic>?> getLatestLocationPing(String sessionId) async {
    fetchedPingSessionIds.add(sessionId);
    return {
      'latitude': -6.2,
      'longitude': 106.8,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    };
  }
}

class _StubChatRoomsNotifier extends ChatRoomsNotifier {
  final List<Map<String, dynamic>> _rooms;
  _StubChatRoomsNotifier(this._rooms)
      : super(ChatRepository(SupabaseService())) {
    state = AsyncValue.data(_rooms);
  }

  @override
  Future<void> refreshRooms({bool forceLoading = false, bool silent = true}) async {
    state = AsyncValue.data(_rooms);
  }
}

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

  group('Tugas 2 — Sheet Teruskan', () {
    testWidgets('teruskan_tidak_menampilkan_kontak_vault_di_guest', (
      tester,
    ) async {
      final rooms = [
        {
          'id': 'room-current',
          'name': 'Aktif',
          'avatar': 'A',
          'otherUserId': 'user-a',
          'isGroup': false,
        },
        {
          'id': 'room-visible',
          'name': 'Budi Terlihat',
          'avatar': 'B',
          'otherUserId': 'user-visible',
          'isGroup': false,
        },
        {
          'id': 'room-vault',
          'name': 'Rahasia Vault',
          'avatar': 'R',
          'otherUserId': 'user-vault',
          'isGroup': false,
        },
      ];
      final msg = Message(
        id: 'm1',
        roomId: 'room-current',
        senderId: 'me',
        content: 'Halo',
        type: MessageType.text,
        createdAt: now,
        updatedAt: now,
      );

      Future<void> openSheet(SessionVisibilityGate gate) async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sessionVisibilityGateProvider.overrideWithValue(gate),
              chatRoomsProvider.overrideWith(
                (_) => _StubChatRoomsNotifier(rooms),
              ),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => ElevatedButton(
                    onPressed: () => ChatForwardSheet.show(
                      context,
                      ref: ref,
                      currentRoomId: 'room-current',
                      messages: [msg],
                    ),
                    child: const Text('Buka'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Buka'));
        await tester.pumpAndSettle();
      }

      // Guest: kontak vault tersaring
      await openSheet(
        const SessionVisibilityGate(
          isGuest: true,
          isDuress: false,
          vaultedUserIds: {'user-vault'},
          vaultedRoomIds: {'room-vault'},
        ),
      );
      expect(find.text('Budi Terlihat'), findsOneWidget);
      expect(find.text('Rahasia Vault'), findsNothing);

      // Tutup bottom sheet sebelum membuka sesi Master
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      // Master: semua target tampil
      await openSheet(
        const SessionVisibilityGate(
          isGuest: false,
          isDuress: false,
          vaultedUserIds: {'user-vault'},
          vaultedRoomIds: {'room-vault'},
        ),
      );
      expect(find.text('Budi Terlihat'), findsOneWidget);
      expect(find.text('Rahasia Vault'), findsOneWidget);
    });
  });

  group('Tugas 3 — Banner SOS Guardian, Permintaan Chat, & Kartu Trip Aktif', () {
    testWidgets('banner_sos_guardian_vault_tidak_bernama_di_guest', (
      tester,
    ) async {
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

      final vaultSosSessions = [
        {
          'id': 'sos-1',
          'user_id': 'user-vault',
          'user_name': 'Nama Rahasia SOS',
          'message': 'Tolong',
        },
      ];
      final vaultOnlyTrip = UserTrip(
        id: 'trip-1',
        userId: 'me',
        title: 'Trip Ke Vault',
        originLabel: 'Rumah',
        destinationZone: const TripZone(label: 'Kantor', latitude: 0, longitude: 0),
        guardians: const [
          TripGuardianPermission(id: 'tg-1', guardianId: 'user-vault'),
        ],
        createdAt: now,
        activeDate: DateTime.now(),
      );
      final incomingVaultReq = [
        ChatRequest(
          id: 'req-v',
          senderId: 'user-vault',
          receiverId: 'me',
          invitationNote: 'Halo',
          status: 'pending',
          createdAt: now,
          updatedAt: now,
          senderUsername: 'rahasia_user',
        ),
      ];

      Future<void> pumpHarness(SessionVisibilityGate gate) async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sessionVisibilityGateProvider.overrideWithValue(gate),
              activeGuardedSessionsProvider.overrideWith(
                (_) async => vaultSosSessions,
              ),
              activeTripTodayProvider.overrideWith((_) => vaultOnlyTrip),
              incomingRequestsProvider.overrideWith(
                (_) async => incomingVaultReq,
              ),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: Scaffold(
                body: SingleChildScrollView(
                  child: Column(
                    children: const [
                      GuardianSOSAlertBanner(),
                      ActiveTripCard(),
                      SizedBox(height: 300, child: ChatRequestsScreen()),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
      }

      await pumpHarness(guestGate);
      expect(find.textContaining('Nama Rahasia SOS'), findsNothing);
      expect(find.textContaining('Trip Ke Vault'), findsNothing);
      expect(find.textContaining('rahasia_user'), findsNothing);

      await pumpHarness(masterGate);
      expect(find.textContaining('Nama Rahasia SOS'), findsOneWidget);
      expect(find.textContaining('Trip Ke Vault'), findsOneWidget);
      expect(find.textContaining('rahasia_user'), findsOneWidget);
    });
  });

  group('Tugas 4 — Tracking Guardian', () {
    testWidgets('tracking_guardian_vault_tersaring_di_guest', (tester) async {
      final stubRepo = _StubSosRepository([
        {
          'id': 'sos-visible',
          'user_id': 'user-normal',
          'user_name': 'Andi Terlihat',
          'started_at': now.toIso8601String(),
        },
        {
          'id': 'sos-vault',
          'user_id': 'user-vault',
          'user_name': 'Vault Tersembunyi',
          'started_at': now.toIso8601String(),
        },
      ]);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sessionVisibilityGateProvider.overrideWithValue(
              const SessionVisibilityGate(
                isGuest: true,
                isDuress: false,
                vaultedUserIds: {'user-vault'},
                vaultedRoomIds: {'room-vault'},
              ),
            ),
            sosRepositoryProvider.overrideWithValue(stubRepo),
          ],
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: const GuardianTrackingScreen(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(stubRepo.fetchedPingSessionIds, ['sos-visible']);
      expect(find.text('Andi Terlihat'), findsOneWidget);
      expect(find.text('Vault Tersembunyi'), findsNothing);
    });
  });

  group('Tugas 5 — QuickTrip & Latihan SOS', () {
    testWidgets('quicktrip_penerima_vault_tersaring_di_guest', (tester) async {
      final guardians = [
        Guardian(
          id: 'g-vault',
          ownerId: 'me',
          guardianId: 'user-vault',
          name: 'Guardian Rahasia',
          email: 'vault@example.com',
          permissions: const {'gps': true},
          storageOption: 'stream_only',
          status: 'active',
          createdAt: now,
          updatedAt: now,
        ),
        Guardian(
          id: 'g-visible',
          ownerId: 'me',
          guardianId: 'user-normal',
          name: 'Guardian Terlihat',
          email: 'normal@example.com',
          permissions: const {'gps': true},
          storageOption: 'stream_only',
          status: 'active',
          createdAt: now,
          updatedAt: now,
        ),
      ];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sessionVisibilityGateProvider.overrideWithValue(
              const SessionVisibilityGate(
                isGuest: true,
                isDuress: false,
                vaultedUserIds: {'user-vault'},
                vaultedRoomIds: {'room-vault'},
              ),
            ),
            guardianProvider.overrideWith(
              (ref) => _StubGuardianNotifier(guardians, ref),
            ),
            activeTripTodayProvider.overrideWith((_) => null),
            savedPlacesProvider.overrideWith(
              (_) async => <String, SavedPlace>{},
            ),
          ],
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: const [
                    QuickTripSheet(),
                    SizedBox(height: 400, child: SosDrillScreen()),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.textContaining('Guardian Terlihat'), findsWidgets);
      expect(find.textContaining('Guardian Rahasia'), findsNothing);
    });
  });

  group('Tugas 6 — Tambah Anggota Grup', () {
    testWidgets('tambah_anggota_tidak_memuat_kontak_vault_di_guest', (
      tester,
    ) async {
      final contacts = [
        ContactItem(
          id: 'c-visible',
          contactUserId: 'user-normal',
          username: 'andi_terlihat',
          displayName: 'Andi Terlihat',
          isVaulted: false,
          createdAt: now,
        ),
        // isVaulted = true tanpa berada di hiddenContactUserIds lokal
        ContactItem(
          id: 'c-vault',
          contactUserId: 'user-vault-only-flag',
          username: 'rahasia_vault',
          displayName: 'Kontak Vault Flag',
          isVaulted: true,
          createdAt: now,
        ),
      ];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sessionVisibilityGateProvider.overrideWithValue(
              const SessionVisibilityGate(
                isGuest: true,
                isDuress: false,
                vaultedUserIds: {},
                vaultedRoomIds: {},
              ),
            ),
            userContactsProvider.overrideWith(
              (ref) => _StubContactsNotifier(contacts, ref),
            ),
          ],
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: const Scaffold(
              body: AddGroupMembersSheet(
                roomId: 'group-1',
                existingMemberUserIds: {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('Andi Terlihat'), findsOneWidget);
      expect(find.text('Kontak Vault Flag'), findsNothing);
    });
  });

  group('Tugas 11 — Mutasi Guardian/Trip dari Guest', () {
    test('mutasi guardian dan penerima trip menolak kontak vault di guest & menerima di master', () {
      const guestGate = SessionVisibilityGate(
        isGuest: true,
        isDuress: false,
        vaultedUserIds: {'u-vault'},
        vaultedRoomIds: {'r-vault'},
      );
      const masterGate = SessionVisibilityGate(
        isGuest: false,
        isDuress: false,
        vaultedUserIds: {'u-vault'},
        vaultedRoomIds: {'r-vault'},
      );

      expect(
        AddGuardianScreen.isGuardianTargetAllowed(guestGate, 'u-vault'),
        isFalse,
      );
      expect(
        AddGuardianScreen.isGuardianTargetAllowed(guestGate, 'u-visible'),
        isTrue,
      );
      expect(
        AddGuardianScreen.isGuardianTargetAllowed(masterGate, 'u-vault'),
        isTrue,
      );

      expect(
        guestGate.filterRecipientIds(['u-visible', 'u-vault']),
        ['u-visible'],
      );
      expect(
        masterGate.filterRecipientIds(['u-visible', 'u-vault']),
        ['u-visible', 'u-vault'],
      );
    });
  });
}
