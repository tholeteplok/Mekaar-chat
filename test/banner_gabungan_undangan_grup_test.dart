import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/services/pseudo_pending_request_store.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/models/chat_request_model.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/models/group_invitation_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_request_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/data/services/notification_service.dart';
import 'package:mekaar_chat/data/services/push_notification_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/app_realtime_listener.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/screens/chat_requests_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthState;

class _FakeAuthRepo extends Fake implements AuthRepository {}

class _ControllableAuthNotifier extends AuthNotifier {
  _ControllableAuthNotifier(AuthState initial) : super(_FakeAuthRepo()) {
    state = initial;
  }

  void setStateForTest(AuthState next) {
    state = next;
  }
}

class _FakeSupabaseService extends SupabaseService {
  final SupabaseClient? _fakeClient;
  String? uid;

  _FakeSupabaseService(this._fakeClient, {required this.uid});

  @override
  String? get currentUserId => uid;

  @override
  SupabaseClient get client =>
      _fakeClient ?? (throw StateError('No fake client'));
}

class _MemoryKvAdapter implements PendingRequestKeyValueAdapter {
  final Map<String, String> _store = {};

  @override
  Future<String?> read(String key) async => _store[key];

  @override
  Future<void> write(String key, String value) async {
    _store[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    _store.remove(key);
  }
}

class _FakePrivateContactRepo extends PrivateContactRepository {
  @override
  Future<Set<String>> getHiddenContactUserIds() async => {};

  @override
  Future<Map<String, int>> getContactVaultSlots() async => {};

  @override
  Future<bool> isVaultedHarvested(String userId) async => true;
}

class _FakeContactRepo extends Fake implements ContactRepository {
  @override
  PrivateContactRepository get privateContactRepo => _FakePrivateContactRepo();

  @override
  String? get currentUserId => 'user-me';

  @override
  Future<List<ContactItem>> getContacts() async => const [];
}

class _StubContactsNotifier extends ContactsNotifier {
  _StubContactsNotifier(super.repo, super.ref);

  @override
  Future<void> refreshContacts({bool forceLoading = false}) async {
    state = const AsyncValue.data(<ContactItem>[]);
  }
}

class _StubChatRoomsNotifier
    extends StateNotifier<AsyncValue<List<Map<String, dynamic>>>>
    implements ChatRoomsNotifier {
  _StubChatRoomsNotifier()
      : super(const AsyncValue.data(<Map<String, dynamic>>[]));

  @override
  Future<void> refreshRooms({bool forceLoading = false}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StaleStreamFakeChatRequestRepo extends _CombinedFakeChatRequestRepo {
  int staleStreamValue;

  _StaleStreamFakeChatRequestRepo({this.staleStreamValue = 1});

  @override
  Stream<int> streamPendingRequestsCount() =>
      Stream<int>.value(staleStreamValue);
}

class _CombinedFakeChatRequestRepo extends Fake implements ChatRequestRepository {
  final Map<String, List<ChatRequest>> incomingByUser = {};
  final Map<String, List<GroupInvitation>> groupInvitesByUser = {};
  final List<String> acceptedGroupInviteIds = [];
  final List<String> rejectedGroupInviteIds = [];
  String activeUserId;
  int fetchGroupCalls = 0;
  Object? groupFetchError;

  _CombinedFakeChatRequestRepo({this.activeUserId = 'user-me'});

  List<ChatRequest> get incoming =>
      incomingByUser.putIfAbsent(activeUserId, () => <ChatRequest>[]);

  List<GroupInvitation> get groupInvites =>
      groupInvitesByUser.putIfAbsent(activeUserId, () => <GroupInvitation>[]);

  @override
  Future<List<ChatRequest>> fetchIncomingRequests() async =>
      incoming.where((r) => r.isPending && !r.isExpiredAt()).toList();

  @override
  Future<List<ChatRequest>> fetchOutgoingRequests() async => const [];

  @override
  Stream<int> streamPendingRequestsCount() {
    final current = incoming.where((r) => r.isPending && !r.isExpiredAt()).length;
    return Stream<int>.value(current);
  }

  @override
  Future<List<GroupInvitation>> fetchPendingGroupInvitations() async {
    fetchGroupCalls++;
    if (groupFetchError != null) {
      throw groupFetchError!;
    }
    return List<GroupInvitation>.from(groupInvites);
  }

  @override
  Future<String> acceptGroupInvitation(String invitationId) async {
    acceptedGroupInviteIds.add(invitationId);
    final idx = groupInvites.indexWhere((inv) => inv.id == invitationId);
    final roomId = idx == -1 ? 'room-accepted' : groupInvites[idx].roomId;
    if (idx != -1) {
      groupInvites.removeAt(idx);
    }
    return roomId;
  }

  @override
  Future<void> rejectGroupInvitation(String invitationId) async {
    rejectedGroupInviteIds.add(invitationId);
    groupInvites.removeWhere((inv) => inv.id == invitationId);
  }
}

User _testUser(String id) => User(
  id: id,
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  createdAt: DateTime.utc(2026, 12, 26, 0, 0).toIso8601String(),
);

ChatRequest _makeDirectRequest({
  required String id,
  required String senderId,
  String receiverId = 'user-me',
  DateTime? createdAt,
}) {
  final ts = (createdAt ?? DateTime.now().toUtc()).toUtc();
  return ChatRequest(
    id: id,
    senderId: senderId,
    receiverId: receiverId,
    invitationNote: 'Halo, mari terhubung di obrolan.',
    status: 'pending',
    createdAt: ts,
    updatedAt: ts,
    senderUsername: 'user_$senderId',
  );
}

GroupInvitation _makeGroupInvite({
  required String id,
  required String roomId,
  required String inviterId,
  String groupName = 'Grup Rahasia Alpha',
  String inviterName = 'Budi Pengundang',
  DateTime? expiresAt,
}) {
  final now = DateTime.now().toUtc();
  return GroupInvitation(
    id: id,
    roomId: roomId,
    groupName: groupName,
    inviterId: inviterId,
    inviterName: inviterName,
    inviterUsername: 'inviter_$inviterId',
    createdAt: now.subtract(const Duration(minutes: 5)),
    expiresAt: (expiresAt ?? now.add(const Duration(days: 7))).toUtc(),
  );
}

SupabaseClient _createDummySupabaseClient() => SupabaseClient(
  'https://example.supabase.co',
  'anon-test-key',
  authOptions: const AuthClientOptions(autoRefreshToken: false),
  httpClient: MockClient((req) async => http.Response('[]', 200, request: req)),
);

Future<int> _readSettledCount(ProviderContainer container) async {
  int latest = 0;
  final sub = container.listen(
    pendingRequestsCountStreamProvider,
    (_, next) {
      if (next.hasValue) latest = next.value!;
    },
    fireImmediately: true,
  );
  addTearDown(sub.close);
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
  return latest;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    NotificationService.debugNotificationSink = null;
  });

  group('Matriks banner gabungan generik (Opsi 1)', () {
    test('grup saja, 1:1 saja, gabungan grup+1:1, dan undangan kedaluwarsa', () async {
      final repo = _CombinedFakeChatRequestRepo();
      final client = _createDummySupabaseClient();
      addTearDown(client.dispose);

      final container = ProviderContainer(
        overrides: [
          supabaseServiceProvider.overrideWithValue(
            _FakeSupabaseService(client, uid: 'user-me'),
          ),
          authProvider.overrideWith(
            (_) => _ControllableAuthNotifier(
              AuthState(
                unlockMode: AuthUnlockMode.master,
                isPinSet: true,
                user: _testUser('user-me'),
              ),
            ),
          ),
          sessionVisibilityGateProvider.overrideWithValue(
            const SessionVisibilityGate(
              isGuest: false,
              isDuress: false,
              vaultedUserIds: {},
              vaultedRoomIds: {},
            ),
          ),
          chatRequestRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      // 1. Grup pending saja (0 1:1) -> hitungan 1
      repo.groupInvites.add(
        _makeGroupInvite(id: 'gi-1', roomId: 'grp-1', inviterId: 'u-inv1'),
      );
      expect(await _readSettledCount(container), 1);

      // 2. Grup pending + 1:1 pending -> dijumlahkan (2 + 1 = 3)
      repo.groupInvites.add(
        _makeGroupInvite(id: 'gi-2', roomId: 'grp-2', inviterId: 'u-inv2'),
      );
      repo.incoming.add(_makeDirectRequest(id: 'cr-1', senderId: 'u-direct'));
      container.invalidate(pendingGroupInvitationsProvider);
      container.invalidate(pendingRequestsCountStreamProvider);
      expect(await _readSettledCount(container), 3);

      // 3. Undangan grup kedaluwarsa tidak dihitung ke banner
      repo.groupInvites
        ..clear()
        ..add(
          _makeGroupInvite(
            id: 'gi-exp',
            roomId: 'grp-exp',
            inviterId: 'u-inv3',
            expiresAt: DateTime.now().toUtc().subtract(const Duration(minutes: 1)),
          ),
        );
      container.invalidate(pendingGroupInvitationsProvider);
      container.invalidate(pendingRequestsCountStreamProvider);
      expect(await _readSettledCount(container), 1); // hanya cr-1

      // 4. 0 grup + 0 1:1 -> 0
      repo.incoming.clear();
      container.invalidate(pendingRequestsCountStreamProvider);
      expect(await _readSettledCount(container), 0);
    });

    testWidgets('terima dan tolak undangan grup di ChatRequestsScreen langsung menurunkan banner generik', (tester) async {
      final repo = _CombinedFakeChatRequestRepo();
      repo.groupInvites.addAll([
        _makeGroupInvite(
          id: 'gi-accept',
          roomId: 'grp-a',
          inviterId: 'u-a',
          groupName: 'Grup Alpha',
          inviterName: 'Salma',
        ),
        _makeGroupInvite(
          id: 'gi-reject',
          roomId: 'grp-b',
          inviterId: 'u-b',
          groupName: 'Grup Beta',
          inviterName: 'Raka',
        ),
      ]);
      final store = PseudoPendingRequestStore(
        secureStorage: _MemoryKvAdapter(),
        legacyStorage: _MemoryKvAdapter(),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            supabaseServiceProvider.overrideWithValue(
              _FakeSupabaseService(null, uid: 'user-me'),
            ),
            authProvider.overrideWith(
              (_) => _ControllableAuthNotifier(
                AuthState(
                  unlockMode: AuthUnlockMode.master,
                  isPinSet: true,
                  user: _testUser('user-me'),
                ),
              ),
            ),
            sessionVisibilityGateProvider.overrideWithValue(
              const SessionVisibilityGate(
                isGuest: false,
                isDuress: false,
                vaultedUserIds: {},
                vaultedRoomIds: {},
              ),
            ),
            pseudoPendingRequestStoreProvider.overrideWithValue(store),
            chatRequestRepositoryProvider.overrideWithValue(repo),
            userContactsProvider.overrideWith(
              (ref) => _StubContactsNotifier(_FakeContactRepo(), ref),
            ),
            chatRoomsProvider.overrideWith((_) => _StubChatRoomsNotifier()),
          ],
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Column(
              children: [
                Consumer(
                  builder: (context, ref, _) {
                    final count =
                        ref
                            .watch(pendingRequestsCountStreamProvider)
                            .valueOrNull ??
                        0;
                    return Text(
                      count > 0
                          ? '$count Permintaan Masuk Baru'
                          : 'BANNER_KOSONG',
                    );
                  },
                ),
                const Expanded(child: ChatRequestsScreen()),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Banner generik menampilkan hitungan 2 tanpa nama grup/pengundang di teks banner
      expect(find.text('2 Permintaan Masuk Baru'), findsOneWidget);
      expect(find.text('Grup Alpha'), findsOneWidget);
      expect(find.text('Grup Beta'), findsOneWidget);

      // Terima undangan pertama -> hitungan turun ke 1
      await tester.tap(find.text('Terima').first);
      await tester.pumpAndSettle();
      expect(repo.acceptedGroupInviteIds, ['gi-accept']);
      expect(find.text('1 Permintaan Masuk Baru'), findsOneWidget);

      // Tolak undangan kedua -> banner hilang
      await tester.tap(find.text('Tolak').first);
      await tester.pumpAndSettle();
      expect(repo.rejectedGroupInviteIds, ['gi-reject']);
      expect(find.text('BANNER_KOSONG'), findsOneWidget);
    });
  });

  group('Realtime, interleaving, dan rute notifikasi undangan grup', () {
    test('INSERT, UPDATE (undang ulang), dan DELETE menyegarkan banner & mengirim notifikasi generik berute chatRequests', () async {
      final repo = _CombinedFakeChatRequestRepo();
      final client = _createDummySupabaseClient();
      addTearDown(client.dispose);
      final capturedNotifications = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (payload) async {
        capturedNotifications.add(payload);
      };

      final container = ProviderContainer(
        overrides: [
          supabaseServiceProvider.overrideWithValue(
            _FakeSupabaseService(client, uid: 'user-me'),
          ),
          authProvider.overrideWith(
            (_) => _ControllableAuthNotifier(
              AuthState(
                unlockMode: AuthUnlockMode.master,
                isPinSet: true,
                user: _testUser('user-me'),
              ),
            ),
          ),
          sessionVisibilityGateProvider.overrideWithValue(
            const SessionVisibilityGate(
              isGuest: false,
              isDuress: false,
              vaultedUserIds: {},
              vaultedRoomIds: {},
            ),
          ),
          chatRequestRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      final values = <int>[];
      final sub = container.listen(
        pendingRequestsCountStreamProvider,
        (_, next) {
          if (next.hasValue) values.add(next.value!);
        },
        fireImmediately: true,
      );
      addTearDown(sub.close);
      await Future<void>.delayed(Duration.zero);
      expect(values.last, 0);

      final listener = container.read(appRealtimeListenerProvider);

      // 1. Event INSERT saat daftar chat terbuka
      repo.groupInvites.add(
        _makeGroupInvite(
          id: 'gi-rt-1',
          roomId: 'grp-secret',
          inviterId: 'u-inviter',
          groupName: 'Grup Sangat Rahasia',
          inviterName: 'Agen Rahasia',
        ),
      );
      listener.handleGroupInvitationChange(
        PostgresChangePayload(
          eventType: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'group_invitations',
          commitTimestamp: DateTime.parse('2026-12-26T09:00:00Z'),
          errors: null,
          oldRecord: const {},
          newRecord: const {
            'id': 'gi-rt-1',
            'room_id': 'grp-secret',
            'inviter_id': 'u-inviter',
            'invitee_id': 'user-me',
            'status': 'pending',
          },
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(values.last, 1);
      expect(capturedNotifications, hasLength(1));
      expect(capturedNotifications.last['title'], 'Undangan Grup Baru');
      expect(
        (capturedNotifications.last['title'] as String).contains('Rahasia'),
        isFalse,
      );
      expect(
        (capturedNotifications.last['body'] as String).contains('Rahasia'),
        isFalse,
      );
      expect(
        (capturedNotifications.last['route'] as Map?)?['type'],
        NotificationRouteType.chatRequests.name,
      );

      // 2. Event UPDATE (undang ulang via ON CONFLICT DO UPDATE) tetap menyegarkan + notifikasi
      listener.handleGroupInvitationChange(
        PostgresChangePayload(
          eventType: PostgresChangeEvent.update,
          schema: 'public',
          table: 'group_invitations',
          commitTimestamp: DateTime.parse('2026-12-26T09:05:00Z'),
          errors: null,
          oldRecord: const {'id': 'gi-rt-1'},
          newRecord: const {
            'id': 'gi-rt-1',
            'room_id': 'grp-secret',
            'inviter_id': 'u-inviter',
            'invitee_id': 'user-me',
            'status': 'pending',
          },
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(capturedNotifications, hasLength(2));

      // 3a. Event DELETE milik pengguna lain diabaikan (berkat REPLICA IDENTITY FULL + filter invitee_id)
      final fetchCallsBeforeForeignDelete = repo.fetchGroupCalls;
      listener.handleGroupInvitationChange(
        PostgresChangePayload(
          eventType: PostgresChangeEvent.delete,
          schema: 'public',
          table: 'group_invitations',
          commitTimestamp: DateTime.parse('2026-12-26T09:09:00Z'),
          errors: null,
          oldRecord: const {'id': 'gi-other', 'invitee_id': 'user-other'},
          newRecord: const {},
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(repo.fetchGroupCalls, fetchCallsBeforeForeignDelete);
      expect(values.last, 1);

      // 3b. Event DELETE milik pengguna ini (diterima/ditolak di perangkat lain) menghilangkan banner tanpa notifikasi baru
      repo.groupInvites.clear();
      listener.handleGroupInvitationChange(
        PostgresChangePayload(
          eventType: PostgresChangeEvent.delete,
          schema: 'public',
          table: 'group_invitations',
          commitTimestamp: DateTime.parse('2026-12-26T09:10:00Z'),
          errors: null,
          oldRecord: const {'id': 'gi-rt-1', 'invitee_id': 'user-me'},
          newRecord: const {},
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(values.last, 0);
      expect(capturedNotifications, hasLength(2));

      // 4. Event realtime hilang lalu resume/pull-to-refresh menyegarkan banner
      repo.groupInvites.add(
        _makeGroupInvite(id: 'gi-missed', roomId: 'grp-m', inviterId: 'u-m'),
      );
      container.invalidate(pendingGroupInvitationsProvider);
      container.invalidate(pendingRequestsCountStreamProvider);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(values.last, 1);
    });

    test('roundtrip payload dan gerbang post-unlock untuk NotificationRouteType.chatRequests', () {
      const route = NotificationRoute(type: NotificationRouteType.chatRequests);
      final encoded = route.encodePayload();
      final decoded = NotificationRoute.fromPayload(encoded);
      expect(decoded, isNotNull);
      expect(decoded!.type, NotificationRouteType.chatRequests);
      expect(PushNotificationService.isValidRouteTarget(decoded), isTrue);

      const masterGate = SessionVisibilityGate(
        isGuest: false,
        isDuress: false,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );
      const guestGate = SessionVisibilityGate(
        isGuest: true,
        isDuress: false,
        vaultedUserIds: {'u-vault'},
        vaultedRoomIds: {'grp-vault'},
      );
      const duressGate = SessionVisibilityGate(
        isGuest: false,
        isDuress: true,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );

      expect(
        NotificationService.resolvePostUnlockNotificationTarget(
          route: decoded,
          gate: masterGate,
        ),
        PostUnlockRouteTarget.openRoute,
      );
      expect(
        NotificationService.resolvePostUnlockNotificationTarget(
          route: decoded,
          gate: guestGate,
        ),
        PostUnlockRouteTarget.openRoute,
      );
      expect(
        NotificationService.resolvePostUnlockNotificationTarget(
          route: decoded,
          gate: duressGate,
        ),
        PostUnlockRouteTarget.chatListSilent,
      );
    });
  });

  group('Isolasi sesi: Guest/vault, Duress/Decoy, dan pergantian akun', () {
    test('sesi Guest menyembunyikan undangan dari pengundang vault dan ruang vault di banner, overview, dan notifikasi realtime', () async {
      final repo = _CombinedFakeChatRequestRepo();
      repo.groupInvites.addAll([
        _makeGroupInvite(
          id: 'gi-vault-inviter',
          roomId: 'grp-public',
          inviterId: 'u-vault',
        ),
        _makeGroupInvite(
          id: 'gi-vault-room',
          roomId: 'grp-vault',
          inviterId: 'u-normal',
        ),
        _makeGroupInvite(
          id: 'gi-visible',
          roomId: 'grp-visible',
          inviterId: 'u-normal',
        ),
      ]);
      final client = _createDummySupabaseClient();
      addTearDown(client.dispose);
      final capturedNotifications = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (payload) async {
        capturedNotifications.add(payload);
      };
      final store = PseudoPendingRequestStore(
        secureStorage: _MemoryKvAdapter(),
        legacyStorage: _MemoryKvAdapter(),
      );

      final container = ProviderContainer(
        overrides: [
          supabaseServiceProvider.overrideWithValue(
            _FakeSupabaseService(client, uid: 'user-me'),
          ),
          authProvider.overrideWith(
            (_) => _ControllableAuthNotifier(
              AuthState(
                unlockMode: AuthUnlockMode.decoy,
                isPinSet: true,
                user: _testUser('user-me'),
              ),
            ),
          ),
          sessionVisibilityGateProvider.overrideWithValue(
            const SessionVisibilityGate(
              isGuest: true,
              isDuress: false,
              vaultedUserIds: {'u-vault'},
              vaultedRoomIds: {'grp-vault'},
            ),
          ),
          pseudoPendingRequestStoreProvider.overrideWithValue(store),
          chatRequestRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      // Hanya gi-visible yang dihitung di banner dan tampil di overview
      expect(await _readSettledCount(container), 1);
      final overview = await container.read(chatRequestsOverviewProvider.future);
      expect(overview.groupInvitations.map((g) => g.id).toList(), ['gi-visible']);

      // Realtime INSERT dari pengundang vault tidak boleh memunculkan notifikasi di Guest
      final listener = container.read(appRealtimeListenerProvider);
      listener.handleGroupInvitationChange(
        PostgresChangePayload(
          eventType: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'group_invitations',
          commitTimestamp: DateTime.parse('2026-12-26T09:20:00Z'),
          errors: null,
          oldRecord: const {},
          newRecord: const {
            'id': 'gi-vault-inviter',
            'room_id': 'grp-public',
            'inviter_id': 'u-vault',
            'invitee_id': 'user-me',
            'status': 'pending',
          },
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(capturedNotifications, isEmpty);

      // Realtime INSERT dari pengundang non-vault di ruang non-vault boleh memunculkan notifikasi
      listener.handleGroupInvitationChange(
        PostgresChangePayload(
          eventType: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'group_invitations',
          commitTimestamp: DateTime.parse('2026-12-26T09:21:00Z'),
          errors: null,
          oldRecord: const {},
          newRecord: const {
            'id': 'gi-visible',
            'room_id': 'grp-visible',
            'inviter_id': 'u-normal',
            'invitee_id': 'user-me',
            'status': 'pending',
          },
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(capturedNotifications, hasLength(1));
    });

    test('mode duress dan decoy menyembunyikan banner serta menahan notifikasi realtime', () async {
      final repo = _CombinedFakeChatRequestRepo();
      repo.groupInvites.add(
        _makeGroupInvite(id: 'gi-1', roomId: 'grp-1', inviterId: 'u-1'),
      );
      repo.incoming.add(_makeDirectRequest(id: 'cr-1', senderId: 'u-1'));
      final client = _createDummySupabaseClient();
      addTearDown(client.dispose);
      final capturedNotifications = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (payload) async {
        capturedNotifications.add(payload);
      };

      final container = ProviderContainer(
        overrides: [
          supabaseServiceProvider.overrideWithValue(
            _FakeSupabaseService(client, uid: 'user-me'),
          ),
          authProvider.overrideWith(
            (_) => _ControllableAuthNotifier(
              AuthState(
                unlockMode: AuthUnlockMode.master,
                isPinSet: true,
                user: _testUser('user-me'),
              ),
            ),
          ),
          sessionVisibilityGateProvider.overrideWithValue(
            const SessionVisibilityGate(
              isGuest: false,
              isDuress: true,
              vaultedUserIds: {},
              vaultedRoomIds: {},
            ),
          ),
          chatRequestRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      expect(await _readSettledCount(container), 0);

      final listener = container.read(appRealtimeListenerProvider);
      listener.handleGroupInvitationChange(
        PostgresChangePayload(
          eventType: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'group_invitations',
          commitTimestamp: DateTime.parse('2026-12-26T09:30:00Z'),
          errors: null,
          oldRecord: const {},
          newRecord: const {
            'id': 'gi-1',
            'room_id': 'grp-1',
            'inviter_id': 'u-1',
            'invitee_id': 'user-me',
            'status': 'pending',
          },
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(capturedNotifications, isEmpty);
    });

    test('logout/login ke akun lain tidak mempertahankan cache undangan grup akun lama', () async {
      final repo = _CombinedFakeChatRequestRepo(activeUserId: 'user-a');
      repo.groupInvites.add(
        _makeGroupInvite(id: 'gi-a', roomId: 'grp-a', inviterId: 'u-inv'),
      );
      final client = _createDummySupabaseClient();
      addTearDown(client.dispose);
      final fakeSupabase = _FakeSupabaseService(client, uid: 'user-a');
      final authNotifier = _ControllableAuthNotifier(
        AuthState(
          unlockMode: AuthUnlockMode.master,
          isPinSet: true,
          user: _testUser('user-a'),
        ),
      );

      final container = ProviderContainer(
        overrides: [
          supabaseServiceProvider.overrideWithValue(fakeSupabase),
          authProvider.overrideWith((_) => authNotifier),
          sessionVisibilityGateProvider.overrideWithValue(
            const SessionVisibilityGate(
              isGuest: false,
              isDuress: false,
              vaultedUserIds: {},
              vaultedRoomIds: {},
            ),
          ),
          chatRequestRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      final values = <int>[];
      final sub = container.listen(
        pendingRequestsCountStreamProvider,
        (_, next) {
          if (next.hasValue) values.add(next.value!);
        },
        fireImmediately: true,
      );
      addTearDown(sub.close);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(values.last, 1);

      // Ganti sesi ke akun B yang tidak punya undangan
      fakeSupabase.uid = 'user-b';
      repo.activeUserId = 'user-b';
      authNotifier.setStateForTest(
        AuthState(
          unlockMode: AuthUnlockMode.master,
          isPinSet: true,
          user: _testUser('user-b'),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(values.last, 0);
    });
  });

  group('Propagasi error undangan grup & interleaving pemulihan', () {
    test('provider error dilempar, hitungan 1:1 tetap tampil saat grup error, dan 0 tanpa crash saat 1:1 kosong', () async {
      final repo = _CombinedFakeChatRequestRepo()
        ..groupFetchError = StateError('RPC get_my_pending_group_invitations gagal');
      repo.incoming.add(_makeDirectRequest(id: 'cr-only', senderId: 'u-direct'));

      final container = ProviderContainer(
        overrides: [
          supabaseServiceProvider.overrideWithValue(
            _FakeSupabaseService(null, uid: 'user-me'),
          ),
          authProvider.overrideWith(
            (_) => _ControllableAuthNotifier(
              AuthState(
                unlockMode: AuthUnlockMode.master,
                isPinSet: true,
                user: _testUser('user-me'),
              ),
            ),
          ),
          sessionVisibilityGateProvider.overrideWithValue(
            const SessionVisibilityGate(
              isGuest: false,
              isDuress: false,
              vaultedUserIds: {},
              vaultedRoomIds: {},
            ),
          ),
          chatRequestRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      // 1. Provider undangan grup sendiri wajib berstatus error (tidak ditelan jadi [])
      await expectLater(
        () => container.read(pendingGroupInvitationsProvider.future),
        throwsA(isA<StateError>()),
      );
      expect(container.read(pendingGroupInvitationsProvider).hasError, isTrue);

      // 2. Grup error + 1:1 pending 1 -> hitungan banner tetap 1 tanpa crash
      expect(await _readSettledCount(container), 1);

      // 3. Grup error + 1:1 kosong -> hitungan banner 0 tanpa crash
      repo.incoming.clear();
      container.invalidate(pendingRequestsCountStreamProvider);
      expect(await _readSettledCount(container), 0);
    });

    testWidgets('layar Permintaan Chat menampilkan keadaan error saat grup error sambil banner 1:1 tetap 1 Permintaan Masuk Baru', (tester) async {
      final repo = _CombinedFakeChatRequestRepo()
        ..groupFetchError = Exception('Koneksi undangan grup terputus');
      repo.incoming.add(_makeDirectRequest(id: 'cr-1', senderId: 'u-direct'));
      final store = PseudoPendingRequestStore(
        secureStorage: _MemoryKvAdapter(),
        legacyStorage: _MemoryKvAdapter(),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            supabaseServiceProvider.overrideWithValue(
              _FakeSupabaseService(null, uid: 'user-me'),
            ),
            authProvider.overrideWith(
              (_) => _ControllableAuthNotifier(
                AuthState(
                  unlockMode: AuthUnlockMode.master,
                  isPinSet: true,
                  user: _testUser('user-me'),
                ),
              ),
            ),
            sessionVisibilityGateProvider.overrideWithValue(
              const SessionVisibilityGate(
                isGuest: false,
                isDuress: false,
                vaultedUserIds: {},
                vaultedRoomIds: {},
              ),
            ),
            pseudoPendingRequestStoreProvider.overrideWithValue(store),
            chatRequestRepositoryProvider.overrideWithValue(repo),
            userContactsProvider.overrideWith(
              (ref) => _StubContactsNotifier(_FakeContactRepo(), ref),
            ),
            chatRoomsProvider.overrideWith((_) => _StubChatRoomsNotifier()),
          ],
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Column(
              children: [
                Consumer(
                  builder: (context, ref, _) {
                    final count =
                        ref
                            .watch(pendingRequestsCountStreamProvider)
                            .valueOrNull ??
                        0;
                    return Text(
                      count > 0
                          ? '$count Permintaan Masuk Baru'
                          : 'BANNER_KOSONG',
                    );
                  },
                ),
                const Expanded(child: ChatRequestsScreen()),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Banner 1:1 tetap tampil dengan teks terkunci
      expect(find.text('1 Permintaan Masuk Baru'), findsOneWidget);
      // Layar Permintaan Chat menampilkan error state yang ada, bukan kosong
      expect(find.text('Gagal Memuat Permintaan'), findsOneWidget);
      expect(find.text('Coba Lagi'), findsOneWidget);
      expect(find.text('Tidak Ada Permintaan'), findsNothing);
    });

    test('interleaving: error grup tiba sesudah banner tampil lalu penyegaran berhasil mengembalikan hitungan gabungan tanpa banner basi', () async {
      final repo = _CombinedFakeChatRequestRepo();
      repo.incoming.add(_makeDirectRequest(id: 'cr-1', senderId: 'u-direct'));
      repo.groupInvites.add(
        _makeGroupInvite(id: 'gi-1', roomId: 'grp-1', inviterId: 'u-inv1'),
      );

      final container = ProviderContainer(
        overrides: [
          supabaseServiceProvider.overrideWithValue(
            _FakeSupabaseService(null, uid: 'user-me'),
          ),
          authProvider.overrideWith(
            (_) => _ControllableAuthNotifier(
              AuthState(
                unlockMode: AuthUnlockMode.master,
                isPinSet: true,
                user: _testUser('user-me'),
              ),
            ),
          ),
          sessionVisibilityGateProvider.overrideWithValue(
            const SessionVisibilityGate(
              isGuest: false,
              isDuress: false,
              vaultedUserIds: {},
              vaultedRoomIds: {},
            ),
          ),
          chatRequestRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      final values = <int>[];
      final sub = container.listen(
        pendingRequestsCountStreamProvider,
        (_, next) {
          if (next.hasValue) values.add(next.value!);
        },
        fireImmediately: true,
      );
      addTearDown(sub.close);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      // Awal: 1 direct + 1 grup = 2
      expect(values.last, 2);

      // Error grup tiba sesudah banner tampil -> tidak menahan nilai basi grup (turun ke 1 direct)
      repo.groupFetchError = StateError('Timeout sementara');
      container.invalidate(pendingGroupInvitationsProvider);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(container.read(pendingGroupInvitationsProvider).hasError, isTrue);
      expect(values.last, 1);

      // Penyegaran berikutnya berhasil dengan 2 undangan grup -> kembali ke gabungan 1 + 2 = 3
      repo.groupFetchError = null;
      repo.groupInvites.add(
        _makeGroupInvite(id: 'gi-2', roomId: 'grp-2', inviterId: 'u-inv2'),
      );
      container.invalidate(pendingGroupInvitationsProvider);
      container.invalidate(pendingRequestsCountStreamProvider);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(container.read(pendingGroupInvitationsProvider).hasError, isFalse);
      expect(values.last, 3);
    });
  });

  group('Guardrail struktural banner gabungan generik & migrasi 195', () {
    test('banner daftar chat, repository, realtime DELETE filter, migrasi 195, dan probe 195 memenuhi kriteria mesin', () {
      final repoSrc = File(
        'lib/data/repositories/chat_request_repository.dart',
      ).readAsStringSync();
      expect(repoSrc, contains('pendingGroupInvitationsProvider'));
      expect(repoSrc, contains('gate.filterGroupInvitations'));
      expect(repoSrc, contains('visibleDirectCount + visibleGroupCount'));
      expect(repoSrc, contains('if (asyncVal.hasError) return 0;'));
      final groupProviderStart =
          repoSrc.indexOf('final pendingGroupInvitationsProvider =');
      final countProviderStart =
          repoSrc.indexOf('final pendingRequestsCountStreamProvider =');
      expect(groupProviderStart, greaterThan(0));
      expect(countProviderStart, greaterThan(groupProviderStart));
      final groupProviderSlice = repoSrc.substring(
        groupProviderStart,
        countProviderStart,
      );
      expect(groupProviderSlice.contains('catch'), isFalse);

      final chatListSrc = File(
        'lib/features/chat/screens/chat_list_screen.dart',
      ).readAsStringSync();
      expect(chatListSrc, contains(r"'$count Permintaan Masuk Baru'"));
      expect(
        RegExp(r'ref\.invalidate\(pendingGroupInvitationsProvider\);')
            .allMatches(chatListSrc)
            .length,
        greaterThanOrEqualTo(3),
      );

      final realtimeSrc = File(
        'lib/features/chat/providers/app_realtime_listener.dart',
      ).readAsStringSync();
      expect(realtimeSrc, contains('handleGroupInvitationChange'));
      expect(realtimeSrc, contains('PostgresChangeEvent.update'));
      expect(realtimeSrc, contains('PostgresChangeEvent.delete'));
      expect(realtimeSrc, contains('showGroupInvitationNotification'));
      expect(realtimeSrc, contains('LocalMessageDatabase.instance.isDecoy'));
      // Listener DELETE group_invitations wajib punya filter invitee_id
      final deleteBlockRegex = RegExp(
        r"event:\s*PostgresChangeEvent\.delete,\s*"
        r"schema:\s*'public',\s*"
        r"table:\s*'group_invitations',\s*"
        r"filter:\s*PostgresChangeFilter\(\s*"
        r"type:\s*PostgresChangeFilterType\.eq,\s*"
        r"column:\s*'invitee_id',\s*"
        r"value:\s*userId,\s*\),\s*"
        r"callback:\s*handleGroupInvitationChange,",
      );
      expect(deleteBlockRegex.hasMatch(realtimeSrc), isTrue);
      expect(realtimeSrc.contains('!isDelete && inviteeId != userId'), isFalse);

      final mainSrc = File('lib/main.dart').readAsStringSync();
      expect(mainSrc, contains('case NotificationRouteType.chatRequests:'));
      expect(mainSrc, contains('AppRoutes.chatRequests'));

      final mig195 = File(
        'supabase/migrations/195_group_invitations_replica_identity_full.sql',
      ).readAsStringSync();
      expect(
        RegExp(r'REPLICA IDENTITY FULL').allMatches(mig195).length,
        1,
      );
      expect(
        mig195,
        contains('ALTER TABLE public.group_invitations REPLICA IDENTITY FULL;'),
      );
      expect(mig195.contains('CREATE POLICY'), isFalse);
      expect(mig195.contains('CREATE OR REPLACE FUNCTION'), isFalse);
      expect(mig195.contains('ALTER PUBLICATION'), isFalse);
      expect(mig195.contains('cron.schedule'), isFalse);

      final probe195 = File(
        'supabase/probes/probe_group_invitations_replica_identity_195.sql',
      ).readAsStringSync();
      expect(probe195, contains('187'));
      expect(probe195, contains('195'));
      expect(probe195, contains('01_tabel_group_invitations_ada'));
      expect(probe195, contains('02_relreplident_full'));
      expect(probe195, contains('03_terdaftar_di_supabase_realtime'));
      expect(probe195, contains("relreplident"));
      expect(probe195, contains('supabase_realtime'));
      expect(probe195, contains("'PASS'"));
      expect(probe195, contains("'FAIL'"));
      expect(
        RegExp(r'\b(INSERT|UPDATE|DELETE|ALTER|DROP|CREATE)\b', caseSensitive: false)
            .hasMatch(probe195),
        isFalse,
      );
    });
  });

  group('Regresi banner ada tapi Permintaan Chat kosong', () {
    test('banner_selaras_dengan_fetch_saat_stream_basi_master', () async {
      final repo = _StaleStreamFakeChatRequestRepo(staleStreamValue: 1);
      final container = ProviderContainer(
        overrides: [
          sessionVisibilityGateProvider.overrideWithValue(
            const SessionVisibilityGate(
              isGuest: false,
              isDuress: false,
              vaultedUserIds: {},
              vaultedRoomIds: {},
            ),
          ),
          chatRequestRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      // Stream basi mengembalikan 1, namun fetchIncomingRequests() & groupInvites kosong
      expect(await _readSettledCount(container), 0);

      // Saat fetch juga memiliki 1 permintaan, banner cocok = 1
      final now = DateTime.now().toUtc();
      repo.incoming.add(
        ChatRequest(
          id: 'req-1',
          senderId: 'sender-1',
          receiverId: 'user-me',
          invitationNote: 'Halo, izin terhubung ya.',
          status: 'pending',
          createdAt: now,
          updatedAt: now,
        ),
      );
      container.invalidate(pendingRequestsCountStreamProvider);
      expect(await _readSettledCount(container), 1);
    });

    test('permintaan_masuk_baru_tidak_tampil_kosong_dari_cache_lama', () async {
      final repo = _CombinedFakeChatRequestRepo();
      final store = PseudoPendingRequestStore(
        secureStorage: _MemoryKvAdapter(),
        legacyStorage: _MemoryKvAdapter(),
      );
      final fakeClient = _createDummySupabaseClient();
      addTearDown(fakeClient.dispose);
      final container = ProviderContainer(
        overrides: [
          supabaseServiceProvider.overrideWithValue(
            _FakeSupabaseService(fakeClient, uid: 'user-me'),
          ),
          sessionVisibilityGateProvider.overrideWithValue(
            const SessionVisibilityGate(
              isGuest: false,
              isDuress: false,
              vaultedUserIds: {},
              vaultedRoomIds: {},
            ),
          ),
          pseudoPendingRequestStoreProvider.overrideWithValue(store),
          chatRequestRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      // Buka pertama saat kosong
      final sub1 = container.listen(chatRequestsOverviewProvider, (_, _) {});
      final first = await container.read(chatRequestsOverviewProvider.future);
      expect(first.incoming, isEmpty);
      sub1.close();

      // Biarkan autoDispose membersihkan cache provider
      await Future<void>.delayed(Duration.zero);

      // Tambah permintaan masuk baru
      final now = DateTime.now().toUtc();
      repo.incoming.add(
        ChatRequest(
          id: 'req-fresh',
          senderId: 'sender-fresh',
          receiverId: 'user-me',
          invitationNote: 'Permintaan baru setelah layar ditutup.',
          status: 'pending',
          createdAt: now,
          updatedAt: now,
        ),
      );

      // Buka lagi: tidak boleh menahan cache kosong lama
      final sub2 = container.listen(chatRequestsOverviewProvider, (_, _) {});
      addTearDown(sub2.close);
      final second = await container.read(chatRequestsOverviewProvider.future);
      expect(second.incoming.map((r) => r.id).toList(), ['req-fresh']);
    });

    test('realtime_chat_requests_insert_dan_delete_menyegarkan_overview', () async {
      final repo = _CombinedFakeChatRequestRepo();
      final store = PseudoPendingRequestStore(
        secureStorage: _MemoryKvAdapter(),
        legacyStorage: _MemoryKvAdapter(),
      );
      final fakeClient = _createDummySupabaseClient();
      addTearDown(fakeClient.dispose);
      final container = ProviderContainer(
        overrides: [
          supabaseServiceProvider.overrideWithValue(
            _FakeSupabaseService(fakeClient, uid: 'user-me'),
          ),
          sessionVisibilityGateProvider.overrideWithValue(
            const SessionVisibilityGate(
              isGuest: false,
              isDuress: false,
              vaultedUserIds: {},
              vaultedRoomIds: {},
            ),
          ),
          pseudoPendingRequestStoreProvider.overrideWithValue(store),
          chatRequestRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      final sub = container.listen(chatRequestsOverviewProvider, (_, _) {});
      addTearDown(sub.close);
      expect((await container.read(chatRequestsOverviewProvider.future)).incoming, isEmpty);

      final listener = container.read(appRealtimeListenerProvider);
      final now = DateTime.now().toUtc();
      repo.incoming.add(
        ChatRequest(
          id: 'req-rt-1',
          senderId: 'sender-rt',
          receiverId: 'user-me',
          invitationNote: 'Halo dari event realtime INSERT.',
          status: 'pending',
          createdAt: now,
          updatedAt: now,
        ),
      );
      listener.handleChatRequestInsertOrDelete(
        PostgresChangePayload(
          eventType: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'chat_requests',
          commitTimestamp: now,
          errors: null,
          oldRecord: const {},
          newRecord: const {
            'id': 'req-rt-1',
            'sender_id': 'sender-rt',
            'receiver_id': 'user-me',
            'status': 'pending',
          },
        ),
      );
      expect(
        (await container.read(chatRequestsOverviewProvider.future))
            .incoming
            .map((r) => r.id)
            .toList(),
        ['req-rt-1'],
      );

      // Event DELETE tanpa kolom sender_id/receiver_id (belum REPLICA IDENTITY FULL)
      repo.incoming.clear();
      listener.handleChatRequestInsertOrDelete(
        PostgresChangePayload(
          eventType: PostgresChangeEvent.delete,
          schema: 'public',
          table: 'chat_requests',
          commitTimestamp: now,
          errors: null,
          oldRecord: const {'id': 'req-rt-1'},
          newRecord: const {},
        ),
      );
      expect(
        (await container.read(chatRequestsOverviewProvider.future)).incoming,
        isEmpty,
      );
    });
  });
}
