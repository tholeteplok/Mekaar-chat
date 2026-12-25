import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/services/chat_request_coordination_service.dart';
import 'package:mekaar_chat/core/services/pseudo_pending_request_store.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/core/utils/error_resolver.dart';
import 'package:mekaar_chat/core/widgets/mika_illustration.dart';
import 'package:mekaar_chat/data/models/chat_request_model.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/models/group_invitation_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/block_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_request_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/app_realtime_listener.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/screens/chat_requests_screen.dart';
import 'package:mekaar_chat/features/chat/screens/contact_qr_scan_screen.dart';
import 'package:mekaar_chat/features/chat/screens/contact_settings_screen.dart';
import 'package:mekaar_chat/features/chat/widgets/add_contact_sheet.dart';
import 'package:mekaar_chat/features/chat/widgets/e2ee_security_chip.dart';
import 'package:mekaar_chat/features/chat/widgets/send_chat_invite_dialog.dart';
import 'package:mekaar_chat/features/settings/providers/block_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthState;

class _MemoryKvAdapter implements PendingRequestKeyValueAdapter {
  final Map<String, String> data = {};

  @override
  Future<void> delete(String key) async => data.remove(key);

  @override
  Future<String?> read(String key) async => data[key];

  @override
  Future<void> write(String key, String value) async => data[key] = value;
}

class _FakeSupabaseService extends SupabaseService {
  final SupabaseClient _fakeClient;
  final String? _uid;

  _FakeSupabaseService(this._fakeClient, {String? uid}) : _uid = uid;

  @override
  SupabaseClient get client => _fakeClient;

  @override
  String? get currentUserId => _uid;
}

class _StubAuthNotifier extends AuthNotifier {
  _StubAuthNotifier(AuthState initial)
      : super(AuthRepository(SupabaseService())) {
    state = initial;
  }
}

class _FakePrivateContactRepo implements PrivateContactRepository {
  @override
  Future<Set<String>> getHiddenContactUserIds() async => <String>{};

  @override
  Future<Set<String>> getHiddenRoomIds() async => <String>{};

  @override
  Future<bool> isVaultedHarvested(String userId) async => true;

  @override
  Future<Map<String, int>> getContactVaultSlots() async => <String, int>{};

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TrackingContactRepo implements ContactRepository {
  final _FakePrivateContactRepo _privateRepo = _FakePrivateContactRepo();
  final List<ContactItem> contacts = [];
  int addContactCalls = 0;

  @override
  String? get currentUserId => 'me';

  @override
  PrivateContactRepository get privateContactRepo => _privateRepo;

  @override
  Future<List<ContactItem>> getContacts() async => List.from(contacts);

  @override
  Future<void> addContact(String contactUserId, {String? aliasName}) async {
    addContactCalls++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubContactsNotifier extends ContactsNotifier {
  final _TrackingContactRepo trackingRepo;
  int refreshCalls = 0;

  _StubContactsNotifier(this.trackingRepo, Ref ref) : super(trackingRepo, ref) {
    state = AsyncValue.data(List.from(trackingRepo.contacts));
  }

  @override
  Future<void> refreshContacts({bool forceLoading = false}) async {
    refreshCalls++;
    state = AsyncValue.data(List.from(trackingRepo.contacts));
  }

  @override
  Future<void> addContact(String contactUserId, {String? aliasName}) async {
    await trackingRepo.addContact(contactUserId, aliasName: aliasName);
  }
}

class _StubChatRoomsNotifier
    extends StateNotifier<AsyncValue<List<Map<String, dynamic>>>>
    implements ChatRoomsNotifier {
  int refreshCalls = 0;
  int getOrCreateCalls = 0;

  _StubChatRoomsNotifier() : super(const AsyncValue.data([]));

  @override
  Future<void> refreshRooms({bool forceLoading = false}) async {
    refreshCalls++;
  }

  @override
  Future<String> getOrCreateRoom(
    String otherUserId,
    String type, {
    bool screenshotEnabled = true,
  }) async {
    getOrCreateCalls++;
    return 'room_$otherUserId';
  }

  @override
  Future<void> reloadFromLocalCache({bool syncRemoteInBackground = true}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeBlockRepository extends BlockRepository {
  _FakeBlockRepository() : super(SupabaseService());

  @override
  Future<bool> isBlocked(String targetUserId) async => false;
}

class _FakeSearchChatRepo extends ChatRepository {
  final Map<String, Map<String, dynamic>> profiles;

  _FakeSearchChatRepo(this.profiles) : super(SupabaseService());

  @override
  Future<Map<String, dynamic>?> searchProfile(String query) async =>
      profiles[query];

  @override
  Future<DateTime?> getLastSeen(String userId) async => null;

  @override
  Future<bool> isRoomProtocolV2Active(String roomId) async => false;
}

class _MatrixFakeChatRequestRepo extends ChatRequestRepository {
  final List<ChatRequest> incoming = [];
  final List<ChatRequest> outgoing = [];
  final List<ChatRequest> accepted = [];
  final Set<String> bilateralContacts = {};
  final Set<String> oneWayContacts = {};
  final Set<String> normalRooms = {};
  final Set<String> rejectedOld = {};
  final Set<String> expiredOld = {};
  final Set<String> acceptedAtSendTime = {};
  final String currentUid;
  int sendCalls = 0;
  int streamSubscriptions = 0;
  String? lastSendError;

  _MatrixFakeChatRequestRepo({required this.currentUid})
      : super(SupabaseService(), _FakeBlockRepository());

  @override
  Future<bool> hasAcceptedRelation(String otherUserId) async {
    return accepted.any(
          (r) =>
              r.isAccepted &&
              ((r.senderId == currentUid && r.receiverId == otherUserId) ||
                  (r.senderId == otherUserId && r.receiverId == currentUid)),
        ) ||
        bilateralContacts.contains(otherUserId) ||
        normalRooms.contains(otherUserId);
  }

  @override
  Future<bool> isChatApproved(String otherUserId) async =>
      hasAcceptedRelation(otherUserId);

  @override
  Future<List<ChatRequest>> fetchIncomingRequests() async =>
      incoming.where((r) => r.isPending).toList();

  @override
  Future<List<ChatRequest>> fetchOutgoingRequests() async =>
      outgoing.where((r) => r.isPending).toList();

  @override
  Future<List<GroupInvitation>> fetchPendingGroupInvitations() async =>
      const [];

  @override
  Future<bool> hasActiveOutgoingPending(String receiverId) async =>
      outgoing.any((r) => r.receiverId == receiverId && r.isPending);

  @override
  Future<void> acceptRequest(String requestId) async {
    final idx = incoming.indexWhere((r) => r.id == requestId);
    if (idx != -1) {
      final req = incoming.removeAt(idx);
      accepted.add(
        ChatRequest(
          id: req.id,
          senderId: req.senderId,
          receiverId: req.receiverId,
          invitationNote: req.invitationNote,
          status: 'accepted',
          createdAt: req.createdAt,
          updatedAt: DateTime.parse('2026-12-25T02:05:00Z'),
        ),
      );
      bilateralContacts.add(req.senderId);
    }
  }

  @override
  Future<ChatRequest> sendChatRequest({
    required String receiverId,
    required String invitationNote,
    bool viaQrCode = false,
  }) async {
    sendCalls++;
    if (acceptedAtSendTime.contains(receiverId) ||
        await hasAcceptedRelation(receiverId)) {
      lastSendError = 'AlreadyContactException';
      throw const AlreadyContactException();
    }
    if (await hasActiveOutgoingPending(receiverId)) {
      lastSendError = 'DuplicateChatRequestException';
      throw const DuplicateChatRequestException();
    }
    final created = ChatRequest(
      id: 'new_pending_$sendCalls',
      senderId: currentUid,
      receiverId: receiverId,
      invitationNote: invitationNote,
      status: 'pending',
      viaQrCode: viaQrCode,
      createdAt: DateTime.parse('2026-12-25T02:10:00Z'),
      updatedAt: DateTime.parse('2026-12-25T02:10:00Z'),
    );
    outgoing.add(created);
    return created;
  }

  @override
  Stream<int> streamPendingRequestsCount() {
    streamSubscriptions++;
    final controller = StreamController<int>();
    controller.add(incoming.where((r) => r.isPending).length);
    return controller.stream;
  }
}

class _FakeV2Bridge implements ProtocolV2NativeBridge {
  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async =>
      BigInt.one;

  @override
  Future<void> closeEngine({
    required BigInt handleId,
    required BigInt? masterKeySlotId,
  }) async {}

  @override
  Future<bool> initOutboundSession({
    required BigInt handleId,
    required String peerBundleJson,
    bool allowIdentityChange = false,
  }) async =>
      false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeV2Transport implements ProtocolV2RemoteTransport {
  Object? nextClaimError;
  Map<String, dynamic> nextClaimResult = {
    'profile_id': 'peer-approved-only',
    'device_id': 'dev-1',
    'device_epoch': 1,
    'bundle_version': 2,
    'bundle_serial': 1,
    'identity_x25519': base64Encode(List<int>.filled(32, 1)),
    'identity_ed25519': base64Encode(List<int>.filled(32, 2)),
    'pq_pk': base64Encode(List<int>.filled(64, 3)),
    'bundle_signature': base64Encode(List<int>.filled(64, 4)),
    'olm_otk': {
      'key_id': 'otk-1',
      'public_key': base64Encode(List<int>.filled(32, 5)),
      'signature': base64Encode(List<int>.filled(64, 6)),
      'is_fallback': false,
    },
    'used_fallback': false,
  };

  @override
  Future<Map<String, dynamic>> claimPrekeyBundle(String targetProfileId) async {
    final err = nextClaimError;
    if (err != null) throw err;
    return nextClaimResult;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final fixedNow = DateTime.parse('2026-12-25T02:00:00Z');
  const meId = '00000000-0000-0000-0000-000000000001';
  const peerId = '00000000-0000-0000-0000-000000000002';

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    ProtocolV2Service.instance.protocolV2EnabledOverride = null;
  });

  testWidgets(
    'banner_undangan_tidak_muncul_lagi_sesudah_diterima_dan_chat',
    (tester) async {
      final recentNow = DateTime.now().toUtc().subtract(
        const Duration(minutes: 2),
      );
      final fakeRepo = _MatrixFakeChatRequestRepo(currentUid: 'me');
      fakeRepo.incoming.add(
        ChatRequest(
          id: 'req-1',
          senderId: 'u-peer',
          receiverId: 'me',
          invitationNote: 'Halo, mari terhubung di obrolan.',
          status: 'pending',
          createdAt: recentNow,
          updatedAt: recentNow,
          senderUsername: 'peer_user',
        ),
      );
      final store = PseudoPendingRequestStore(
        secureStorage: _MemoryKvAdapter(),
        legacyStorage: _MemoryKvAdapter(),
      );
      const masterGate = SessionVisibilityGate(
        isGuest: false,
        isDuress: false,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );
      final testUser = User(
        id: 'me',
        appMetadata: const {},
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: recentNow.toIso8601String(),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith(
              (_) => _StubAuthNotifier(
                AuthState(
                  unlockMode: AuthUnlockMode.master,
                  isPinSet: true,
                  user: testUser,
                ),
              ),
            ),
            sessionVisibilityGateProvider.overrideWithValue(masterGate),
            pseudoPendingRequestStoreProvider.overrideWithValue(store),
            chatRequestRepositoryProvider.overrideWithValue(fakeRepo),
            userContactsProvider.overrideWith(
              (ref) => _StubContactsNotifier(_TrackingContactRepo(), ref),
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
                      count > 0 ? 'BANNER:$count' : 'BANNER:HIDDEN',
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
      expect(find.text('BANNER:1'), findsOneWidget);
      expect(find.text('Terima Undangan'), findsOneWidget);

      await tester.tap(find.text('Terima Undangan'));
      await tester.pumpAndSettle();

      expect(fakeRepo.accepted, hasLength(1));
      expect(find.text('BANNER:HIDDEN'), findsOneWidget);
      expect(fakeRepo.streamSubscriptions, greaterThanOrEqualTo(2));

      // Setelah sudah diterima & chat, promosi pending semu tidak boleh mengirim pending baru
      await store.createPseudoPending(
        senderId: 'me',
        receiverId: 'u-peer',
        invitationNote: 'Pending semu lama dari sesi sebelumnya.',
        receiverUsername: 'peer_user',
        now: recentNow,
      );
      final coordinator = ChatRequestCoordinationService.fromRepository(
        gate: masterGate,
        pseudoStore: store,
        currentUserId: 'me',
        repository: fakeRepo,
      );
      final promoted = await coordinator.promoteEligiblePseudoRequests(
        now: recentNow.add(const Duration(minutes: 5)),
      );
      expect(promoted, isEmpty);
      expect(fakeRepo.sendCalls, 0);
      expect(
        await store.hasActivePendingFor('u-peer', senderId: 'me', now: recentNow),
        isFalse,
      );
    },
  );

  group('Matriks penjaga relasi (7 status x semua jalur)', () {
    const cases = [
      ('accepted_two_way', true),
      ('bilateral_contact', true),
      ('room_normal_only', true),
      ('no_relation', false),
      ('active_pending', false),
      ('rejected_old', false),
      ('expired_old', false),
    ];

    void seedScenario(_MatrixFakeChatRequestRepo repo, String name, String target) {
      switch (name) {
        case 'accepted_two_way':
          repo.accepted.addAll([
            ChatRequest(
              id: 'a1',
              senderId: 'me',
              receiverId: target,
              invitationNote: 'Accepted 1',
              status: 'accepted',
              createdAt: fixedNow,
              updatedAt: fixedNow,
            ),
            ChatRequest(
              id: 'a2',
              senderId: target,
              receiverId: 'me',
              invitationNote: 'Accepted 2',
              status: 'accepted',
              createdAt: fixedNow,
              updatedAt: fixedNow,
            ),
          ]);
          break;
        case 'bilateral_contact':
          repo.bilateralContacts.add(target);
          break;
        case 'room_normal_only':
          repo.normalRooms.add(target);
          break;
        case 'active_pending':
          repo.outgoing.add(
            ChatRequest(
              id: 'p1',
              senderId: 'me',
              receiverId: target,
              invitationNote: 'Masih pending',
              status: 'pending',
              createdAt: fixedNow,
              updatedAt: fixedNow,
            ),
          );
          break;
        case 'rejected_old':
          repo.rejectedOld.add(target);
          break;
        case 'expired_old':
          repo.expiredOld.add(target);
          break;
        case 'no_relation':
        default:
          break;
      }
    }

    test('sendOrCreatePendingRequest & promoteEligiblePseudoRequests mematuhi matriks 7 status', () async {
      const masterGate = SessionVisibilityGate(
        isGuest: false,
        isDuress: false,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );

      for (final entry in cases) {
        final name = entry.$1;
        final isAccepted = entry.$2;
        final repo = _MatrixFakeChatRequestRepo(currentUid: 'me');
        seedScenario(repo, name, 'target_$name');
        final store = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        final coord = ChatRequestCoordinationService.fromRepository(
          gate: masterGate,
          pseudoStore: store,
          currentUserId: 'me',
          repository: repo,
        );

        // Jalur 1: kirim manual
        if (isAccepted) {
          await expectLater(
            () => coord.sendOrCreatePendingRequest(
              receiverId: 'target_$name',
              invitationNote: 'Halo, apakah bisa terhubung kembali?',
              receiverUsername: 'u_$name',
              now: fixedNow,
            ),
            throwsA(isA<AlreadyContactException>()),
            reason: 'Status $name wajib menolak pending dengan AlreadyContactException',
          );
          expect(repo.sendCalls, 0);
        } else if (name == 'active_pending') {
          await expectLater(
            () => coord.sendOrCreatePendingRequest(
              receiverId: 'target_$name',
              invitationNote: 'Halo, mencoba kirim ganda saat pending.',
              receiverUsername: 'u_$name',
              now: fixedNow,
            ),
            throwsA(isA<DuplicateChatRequestException>()),
          );
          expect(repo.sendCalls, 0);
        } else {
          final created = await coord.sendOrCreatePendingRequest(
            receiverId: 'target_$name',
            invitationNote: 'Halo, ingin terhubung dengan Anda.',
            receiverUsername: 'u_$name',
            now: fixedNow,
          );
          expect(created.isPending, isTrue, reason: 'Status $name boleh membuat pending');
          expect(repo.sendCalls, 1);
        }

        // Jalur 2: promosi pending semu
        final repo2 = _MatrixFakeChatRequestRepo(currentUid: 'me');
        seedScenario(repo2, name, 'target_$name');
        final store2 = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        await store2.createPseudoPending(
          senderId: 'me',
          receiverId: 'target_$name',
          invitationNote: 'Pending semu uji matriks.',
          now: fixedNow,
        );
        final coord2 = ChatRequestCoordinationService.fromRepository(
          gate: masterGate,
          pseudoStore: store2,
          currentUserId: 'me',
          repository: repo2,
        );
        final promoted = await coord2.promoteEligiblePseudoRequests(now: fixedNow);
        if (isAccepted || name == 'active_pending') {
          expect(promoted, isEmpty, reason: 'Promosi $name tidak boleh kirim pending baru');
          expect(repo2.sendCalls, 0);
        } else {
          expect(promoted, hasLength(1), reason: 'Promosi $name harus mengirim pending');
          expect(repo2.sendCalls, 1);
        }
        expect(
          await store2.hasActivePendingFor('target_$name', senderId: 'me', now: fixedNow),
          isFalse,
        );
      }
    });

    test('fallback REST hasAcceptedRelation aman untuk 2 baris accepted (tanpa maybeSingle)', () async {
      final mockHttp = MockClient((request) async {
        if (request.url.path.endsWith('/rpc/has_accepted_chat_relation')) {
          return http.Response(
            jsonEncode({'code': 'PGRST202', 'message': 'Could not find the function'}),
            404,
            headers: {'content-type': 'application/json'},
            request: request,
          );
        }
        if (request.url.path.endsWith('/chat_requests')) {
          // Simulasikan 2 baris accepted — maybeSingle() lama akan melempar exception dan return false!
          return http.Response(
            jsonEncode([
              {'id': 'acc-1'},
              {'id': 'acc-2'},
            ]),
            200,
            headers: {'content-type': 'application/json'},
            request: request,
          );
        }
        return http.Response(
          '[]',
          200,
          headers: {'content-type': 'application/json'},
          request: request,
        );
      });
      final fakeClient = SupabaseClient(
        'https://example.supabase.co',
        'anon-test-key',
        httpClient: mockHttp,
        authOptions: const AuthClientOptions(autoRefreshToken: false),
      );
      addTearDown(fakeClient.dispose);
      final repo = ChatRequestRepository(
        _FakeSupabaseService(fakeClient, uid: meId),
        _FakeBlockRepository(),
      );

      expect(await repo.hasAcceptedRelation(peerId), isTrue);
      expect(await repo.isChatApproved(peerId), isTrue);
      expect(await repo.hasActiveOutgoingPending(peerId), isTrue);
    });

    testWidgets(
      'QR, SendChatInviteDialog, AddContactSheet, dan ContactSettingsScreen menampilkan Sudah menjadi kontak tanpa ubah alias',
      (tester) async {
        final fakeRepo = _MatrixFakeChatRequestRepo(currentUid: 'me')
          ..bilateralContacts.add('u-kontak');
        final trackingContactRepo = _TrackingContactRepo()
          ..contacts.add(
            ContactItem(
              id: 'c-1',
              contactUserId: 'u-other',
              username: 'other',
              aliasName: 'Alias Tetap',
              createdAt: fixedNow,
            ),
          );
        final roomsNotifier = _StubChatRoomsNotifier();
        final searchRepo = _FakeSearchChatRepo({
          'kontak_user': {
            'id': 'u-kontak',
            'username': 'kontak_user',
            'avatar_url': null,
          },
        });
        final testUser = User(
          id: 'me',
          appMetadata: const {},
          userMetadata: const {},
          aud: 'authenticated',
          createdAt: fixedNow.toIso8601String(),
        );
        const masterGate = SessionVisibilityGate(
          isGuest: false,
          isDuress: false,
          vaultedUserIds: {},
          vaultedRoomIds: {},
        );

        // 1. QR
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [
              authProvider.overrideWith(
                (_) => _StubAuthNotifier(
                  AuthState(
                    unlockMode: AuthUnlockMode.master,
                    isPinSet: true,
                    user: testUser,
                  ),
                ),
              ),
              sessionVisibilityGateProvider.overrideWithValue(masterGate),
              chatRequestRepositoryProvider.overrideWithValue(fakeRepo),
              pseudoPendingRequestStoreProvider.overrideWithValue(
                PseudoPendingRequestStore(
                  secureStorage: _MemoryKvAdapter(),
                  legacyStorage: _MemoryKvAdapter(),
                ),
              ),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: Scaffold(
                body: Builder(
                  builder: (rootCtx) => ElevatedButton(
                    onPressed: () => Navigator.push(
                      rootCtx,
                      MaterialPageRoute<void>(
                        builder: (_) => Scaffold(
                          body: Consumer(
                            builder: (ctx, ref, _) => ElevatedButton(
                              onPressed: () =>
                                  ContactQrScanScreen.handleResolvedTargetScan(
                                    ctx,
                                    ref,
                                    targetUserId: 'u-kontak',
                                    targetUsername: 'kontak_user',
                                  ),
                              child: const Text('RunQr'),
                            ),
                          ),
                        ),
                      ),
                    ),
                    child: const Text('OpenQr'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('OpenQr'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('RunQr'));
        await tester.pumpAndSettle();
        expect(find.text('Sudah menjadi kontak'), findsOneWidget);
        expect(fakeRepo.sendCalls, 0);

        // 2. SendChatInviteDialog
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [
              authProvider.overrideWith(
                (_) => _StubAuthNotifier(
                  AuthState(
                    unlockMode: AuthUnlockMode.master,
                    isPinSet: true,
                    user: testUser,
                  ),
                ),
              ),
              sessionVisibilityGateProvider.overrideWithValue(masterGate),
              chatRequestRepositoryProvider.overrideWithValue(fakeRepo),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => ElevatedButton(
                    onPressed: () => SendChatInviteDialog.show(
                      ctx,
                      receiverId: 'u-kontak',
                      receiverUsername: 'kontak_user',
                    ),
                    child: const Text('OpenInvite'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('OpenInvite'));
        await tester.pumpAndSettle();
        expect(find.text('Sudah menjadi kontak'), findsOneWidget);
        expect(find.text('Kirim Permintaan Chat'), findsNothing);
        expect(fakeRepo.sendCalls, 0);

        // 3. AddContactSheet
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [
              authProvider.overrideWith(
                (_) => _StubAuthNotifier(
                  AuthState(
                    unlockMode: AuthUnlockMode.master,
                    isPinSet: true,
                    user: testUser,
                  ),
                ),
              ),
              supabaseServiceProvider.overrideWithValue(
                _FakeSupabaseService(
                  () {
                    final c = SupabaseClient(
                      'https://example.supabase.co',
                      'anon-test-key',
                      authOptions: const AuthClientOptions(
                        autoRefreshToken: false,
                      ),
                      httpClient: MockClient(
                        (req) async => http.Response('[]', 200, request: req),
                      ),
                    );
                    return c;
                  }(),
                  uid: 'me',
                ),
              ),
              sessionVisibilityGateProvider.overrideWithValue(masterGate),
              blockRepositoryProvider.overrideWithValue(_FakeBlockRepository()),
              chatRepositoryProvider.overrideWithValue(searchRepo),
              chatRequestRepositoryProvider.overrideWithValue(fakeRepo),
              userContactsProvider.overrideWith(
                (ref) => _StubContactsNotifier(trackingContactRepo, ref),
              ),
              chatRoomsProvider.overrideWith((_) => roomsNotifier),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => ElevatedButton(
                    onPressed: () => AddContactSheet.show(ctx),
                    child: const Text('OpenAdd'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('OpenAdd'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'kontak_user');
        await tester.tap(find.text('Cari & Chat'));
        await tester.pumpAndSettle();
        expect(find.text('Sudah menjadi kontak'), findsOneWidget);
        expect(trackingContactRepo.addContactCalls, 0);
        expect(roomsNotifier.getOrCreateCalls, 0);
        expect(fakeRepo.sendCalls, 0);
        expect(trackingContactRepo.contacts.single.aliasName, 'Alias Tetap');

        // 4. ContactSettingsScreen tombol Tambah tidak memanggil addContact / tidak mengubah alias
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [
              authProvider.overrideWith(
                (_) => _StubAuthNotifier(
                  AuthState(
                    unlockMode: AuthUnlockMode.master,
                    isPinSet: true,
                    user: testUser,
                  ),
                ),
              ),
              supabaseServiceProvider.overrideWithValue(
                _FakeSupabaseService(
                  () {
                    final c = SupabaseClient(
                      'https://example.supabase.co',
                      'anon-test-key',
                      authOptions: const AuthClientOptions(
                        autoRefreshToken: false,
                      ),
                      httpClient: MockClient(
                        (req) async => http.Response('null', 200, request: req),
                      ),
                    );
                    return c;
                  }(),
                  uid: 'me',
                ),
              ),
              blockRepositoryProvider.overrideWithValue(_FakeBlockRepository()),
              chatRepositoryProvider.overrideWithValue(searchRepo),
              chatRequestRepositoryProvider.overrideWithValue(fakeRepo),
              userContactsProvider.overrideWith(
                (ref) => _StubContactsNotifier(trackingContactRepo, ref),
              ),
              chatRoomsProvider.overrideWith((_) => roomsNotifier),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: const ContactSettingsScreen(
                roomId: '',
                chatName: 'Kontak Lama',
                chatAvatar: 'K',
                otherUserId: 'u-kontak',
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Tambah'));
        await tester.pumpAndSettle();
        expect(find.text('Sudah menjadi kontak'), findsOneWidget);
        expect(trackingContactRepo.addContactCalls, 0);
        expect(trackingContactRepo.contacts.single.aliasName, 'Alias Tetap');
      },
    );
  });

  group('Interleaving promosi & sinkronisasi banner lintas perangkat', () {
    test('promosi pending semu bersamaan terima pasangan sama tidak menyisakan pending', () async {
      final repo = _MatrixFakeChatRequestRepo(currentUid: 'me')
        ..acceptedAtSendTime.add('u-race');
      final store = PseudoPendingRequestStore(
        secureStorage: _MemoryKvAdapter(),
        legacyStorage: _MemoryKvAdapter(),
      );
      await store.createPseudoPending(
        senderId: 'me',
        receiverId: 'u-race',
        invitationNote: 'Promosi berpacu dengan terima.',
        now: fixedNow,
      );
      final coord = ChatRequestCoordinationService.fromRepository(
        gate: const SessionVisibilityGate(
          isGuest: false,
          isDuress: false,
          vaultedUserIds: {},
          vaultedRoomIds: {},
        ),
        pseudoStore: store,
        currentUserId: 'me',
        repository: repo,
      );

      final promoted = await coord.promoteEligiblePseudoRequests(now: fixedNow);
      expect(promoted, isEmpty);
      expect(repo.outgoing, isEmpty);
      expect(await store.hasActivePendingFor('u-race', senderId: 'me', now: fixedNow), isFalse);
    });

    test('terima di perangkat A tetap menghapus banner perangkat B meski event chat_requests hilang', () async {
      final fakeRepo = _MatrixFakeChatRequestRepo(currentUid: 'user-b');
      fakeRepo.incoming.add(
        ChatRequest(
          id: 'req-b',
          senderId: 'user-a',
          receiverId: 'user-b',
          invitationNote: 'Halo dari perangkat A.',
          status: 'pending',
          createdAt: DateTime.now().toUtc(),
          updatedAt: DateTime.now().toUtc(),
        ),
      );
      final container = ProviderContainer(
        overrides: [
          supabaseServiceProvider.overrideWithValue(
            _FakeSupabaseService(
              () {
                final c = SupabaseClient(
                  'https://example.supabase.co',
                  'anon-test-key',
                  authOptions: const AuthClientOptions(
                    autoRefreshToken: false,
                  ),
                  httpClient: MockClient(
                    (req) async => http.Response('[]', 200, request: req),
                  ),
                );
                addTearDown(c.dispose);
                return c;
              }(),
              uid: 'user-b',
            ),
          ),
          chatRequestRepositoryProvider.overrideWithValue(fakeRepo),
          userContactsProvider.overrideWith(
            (ref) => _StubContactsNotifier(_TrackingContactRepo(), ref),
          ),
          chatRoomsProvider.overrideWith((_) => _StubChatRoomsNotifier()),
        ],
      );
      addTearDown(container.dispose);

      // Subscribe banner count saat 1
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
      expect(values.last, 1);

      // Simulasi: perangkat A menerima -> di perangkat B hanya event user_contacts yang datang
      fakeRepo.incoming.clear();
      final listener = container.read(appRealtimeListenerProvider);
      listener.handleUserContactsChange(
        PostgresChangePayload(
          eventType: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'user_contacts',
          commitTimestamp: DateTime.parse('2026-12-25T02:15:00Z'),
          errors: null,
          oldRecord: const {},
          newRecord: const {'user_id': 'user-b', 'contact_user_id': 'user-a'},
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(values.last, 0);
      expect(fakeRepo.streamSubscriptions, greaterThanOrEqualTo(2));
    });
  });

  group('Keadaan menunggu persetujuan target approved_only (F-4)', () {
    testWidgets(
      'ensurePeerSession 42501 F-4 masuk v2PendingApproval, chip & ErrorResolver ramah, rate limit tidak salah diklasifikasi',
      (tester) async {
        final transport = _FakeV2Transport()
          ..nextClaimError = const PostgrestException(
            message:
                'Tidak diizinkan mengklaim bundle v2 target tanpa relasi aktif',
            code: '42501',
          );
        final service = ProtocolV2Service(
          bridge: _FakeV2Bridge(),
          transport: transport,
        );
        await service.ensureInitialized(
          userId: 'u-me',
          dbPath: '/tmp/f4_wait.redb',
        );

        await expectLater(
          () => service.ensurePeerSession(peerUserId: 'peer-wait'),
          throwsA(isA<ProtocolV2PendingApprovalException>()),
        );
        expect(service.isPeerPendingApproval('peer-wait'), isTrue);

        // Rate limit 42501 tidak boleh dianggap menunggu persetujuan
        expect(
          ProtocolV2Service.isPendingApprovalBundleError(
            const PostgrestException(
              message: 'Rate limit klaim prekey terlampaui (maks 10 per 10 menit)',
              code: '42501',
            ),
          ),
          isFalse,
        );

        // ErrorResolver memetakan ke pesan menunggu (bukan [ERR_SERVER_DATA])
        final resolved = ErrorResolver.resolve(
          const PostgrestException(
            message:
                'Tidak diizinkan mengklaim bundle v2 target tanpa relasi aktif',
            code: '42501',
          ),
        );
        expect(resolved, contains('Menunggu persetujuan penerima'));
        expect(resolved.contains('[ERR_SERVER_DATA]'), isFalse);
        expect(
          ErrorResolver.resolvePose(
            const ProtocolV2PendingApprovalException(peerUserId: 'peer-wait'),
          ),
          MikaPose.ask,
        );

        expect(E2eeRoomStatus.v2PendingApproval.isE2ee, isFalse);

        // E2eeSecurityChip menampilkan keadaan menunggu persetujuan
        var retried = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: E2eeSecurityChip(
                status: E2eeRoomStatus.v2PendingApproval,
                onRetry: () => retried = true,
              ),
            ),
          ),
        );
        expect(find.text('Menunggu persetujuan penerima'), findsOneWidget);
        await tester.tap(find.text('Coba Lagi'));
        expect(retried, isTrue);

        // Setelah klaim diizinkan, status pending terhapus bersih
        transport.nextClaimError = null;
        await service.ensurePeerSession(peerUserId: 'peer-wait');
        expect(service.isPeerPendingApproval('peer-wait'), isFalse);
        await service.closeSession();
      },
    );
  });

  group('Grep struktural Commit 2', () {
    test('seluruh insert chat_requests hanya lewat ChatRequestRepository.sendChatRequest dan semua jalur pakai penjaga', () {
      final libFiles = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'));
      final directInsertRegex = RegExp(
        r"\.from\('chat_requests'\)\s*\.insert\(",
        multiLine: true,
      );
      final insertFiles = <String>[];
      for (final file in libFiles) {
        final content = file.readAsStringSync();
        if (directInsertRegex.hasMatch(content)) {
          insertFiles.add(file.path.replaceAll('\\', '/'));
        }
      }
      expect(insertFiles, ['lib/data/repositories/chat_request_repository.dart']);

      final repoCode = File(
        'lib/data/repositories/chat_request_repository.dart',
      ).readAsStringSync();
      expect(repoCode, contains('if (await hasAcceptedRelation(receiverId))'));
      expect(
        RegExp(
          r"\.eq\('status',\s*'accepted'\)\s*\.maybeSingle\(\)",
        ).hasMatch(repoCode),
        isFalse,
      );
      expect(
        RegExp(
          r"\.eq\('status',\s*'pending'\)[\s\S]{0,60}\.maybeSingle\(\)",
        ).hasMatch(repoCode),
        isFalse,
      );

      final callRepoCode = File(
        'lib/data/repositories/call_repository.dart',
      ).readAsStringSync();
      expect(
        RegExp(
          r"\.eq\('status',\s*'accepted'\)\s*\.maybeSingle\(\)",
        ).hasMatch(callRepoCode),
        isFalse,
      );

      final coordCode = File(
        'lib/core/services/chat_request_coordination_service.dart',
      ).readAsStringSync();
      expect(coordCode, contains('await _hasAcceptedRelation(receiverId)'));
      expect(coordCode, contains('await _hasAcceptedRelation(pseudo.receiverId)'));

      for (final path in const [
        'lib/features/chat/widgets/add_contact_sheet.dart',
        'lib/features/chat/screens/contact_settings_screen.dart',
        'lib/features/chat/widgets/send_chat_invite_dialog.dart',
        'lib/features/chat/screens/contact_qr_scan_screen.dart',
      ]) {
        final src = File(path).readAsStringSync();
        expect(src, contains('hasAcceptedRelation'), reason: path);
        expect(src, contains('Sudah menjadi kontak'), reason: path);
      }

      final reqScreenCode = File(
        'lib/features/chat/screens/chat_requests_screen.dart',
      ).readAsStringSync();
      expect(reqScreenCode, contains('ref.invalidate(pendingRequestsCountStreamProvider);'));
    });
  });
}
