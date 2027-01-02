import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/providers/time_tick_provider.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/group_sender_key_models.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/models/user_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/call_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/repositories/forwarding_protection_repository.dart';
import 'package:mekaar_chat/data/repositories/screen_protection_repository.dart';
import 'package:mekaar_chat/data/services/decrypt_failure_classifier.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/providers/forwarding_protection_provider.dart';
import 'package:mekaar_chat/features/chat/providers/screen_protection_provider.dart';
import 'package:mekaar_chat/features/chat/screens/chat_screen.dart';
import 'package:mekaar_chat/features/chat/services/group_key_recovery_coordinator.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthState;

/// Slice B penutup R1–R10: C19 (sheet/koordinator guest suppress trust
/// global) + C22 (catch luar room classifier, peerPub kosong banner).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  const aliceId = 'alice';
  const salmaId = 'salma';
  final aliceXB64 = base64Encode(List<int>.filled(32, 7));
  final aliceXFp = E2eeService.getPublicKeyFingerprint(aliceXB64);

  Future<({String edB64, String edFp})> aliceIdentity() async {
    final idKey = await Ed25519().newKeyPair();
    final edB64 = base64Encode((await idKey.extractPublicKey()).bytes);
    return (edB64: edB64, edFp: E2eeService.getPublicKeyFingerprint(edB64));
  }

  QuarantinedSkdmCandidate candidate(String groupId, String edFp) =>
      QuarantinedSkdmCandidate(
        groupId: groupId,
        senderId: aliceId,
        keyId: 1,
        chainKey: List<int>.filled(32, 3),
        signingPublicKeyBytes: List<int>.filled(32, 4),
        counter: 0,
        identityEd25519Fingerprint: edFp,
        receivedAtUtc: DateTime.utc(2027, 1, 2),
        expiresAtUtc: DateTime.utc(2027, 2, 2),
      );

  GroupKeyRecoveryCoordinator buildCoord({
    required InMemorySenderKeyStore store,
    required E2eeKeyTrustService trust,
    required ({String edB64, String edFp}) alice,
    bool Function(String, String)? guestCloakGuard,
    bool Function()? isGuestChecker,
    SharedGroupsFinder? sharedGroupsFinder,
  }) {
    return GroupKeyRecoveryCoordinator(
      keyTrustService: trust,
      groupE2eeService: GroupE2eeService(store: store),
      senderKeyStore: store,
      peerKeyFetcher: (_) async =>
          (x25519PublicKey: aliceXB64, ed25519IdentityKey: alice.edB64),
      activeMemberChecker: (_, __, ___) async => true,
      sharedGroupsFinder: sharedGroupsFinder,
      skdmRequester: ({
        required groupId,
        required currentUserId,
        required targetSenderId,
        required keyId,
      }) async {},
      targetedRetryRunner:
          ({required roomId, required senderId, keyId}) async => (
            recoveredCount: 0,
            unrecoverableCounterCount: 0,
            remainingFailedCount: 0,
            fetchFailed: false,
          ),
      guestCloakGuard: guestCloakGuard,
      isDecoyChecker: () => false,
      isGuestChecker: isGuestChecker,
    );
  }

  Future<bool> trustVerified(E2eeKeyTrustService trust) async {
    final record = await trust.readRecordStrict(
      ownerUserId: salmaId,
      peerUserId: aliceId,
      namespace: KeyTrustNamespace.v1,
    );
    return record?.isVerified ?? false;
  }

  group('C19 sheet/koordinator guest', () {
    test(
      'grup terlihat di guest: kandidat pulih, trust global tidak ditandai',
      () async {
        final alice = await aliceIdentity();
        final store = InMemorySenderKeyStore();
        await store.saveQuarantinedCandidate(
          candidate('g-visible', alice.edFp),
        );
        final trust = E2eeKeyTrustService.forTesting();
        final coord = buildCoord(
          store: store,
          trust: trust,
          alice: alice,
          guestCloakGuard: (_, __) => false,
          isGuestChecker: () => true,
        );
        final res = await coord.verifyAndRecoverGroupMember(
          groupId: 'g-visible',
          ownerUserId: salmaId,
          memberUserId: aliceId,
          displayedX25519Fingerprint: aliceXFp,
          displayedEd25519Fingerprint: alice.edFp,
          chatRepository: ChatRepository(SupabaseService()),
        );
        expect(res.status, GroupKeyRecoveryStatus.appliedAndRecovered);
        expect(res.trustMarkSuppressed, isTrue);
        expect(
          await trustVerified(trust),
          isFalse,
          reason: 'verifikasi guest tidak mengakui trust global/vault',
        );
        expect(
          await store.getQuarantinedCandidates(groupId: 'g-visible'),
          isEmpty,
          reason: 'pemulihan grup terlihat tetap berjalan',
        );
        expect(res.buildHonestSummary('Alice'), contains('sesi utama'));
        expect(
          res.buildHonestSummary('Alice'),
          isNot(contains('Kunci Alice terverifikasi')),
        );
      },
    );

    test(
      'tanpa pemeriksa guest: grup bersama cloaked tetap suppress sheet',
      () async {
        final alice = await aliceIdentity();
        final store = InMemorySenderKeyStore();
        await store.saveQuarantinedCandidate(
          candidate('g-visible', alice.edFp),
        );
        await store.saveQuarantinedCandidate(
          candidate('g-cloaked', alice.edFp),
        );
        final trust = E2eeKeyTrustService.forTesting();
        final coord = buildCoord(
          store: store,
          trust: trust,
          alice: alice,
          guestCloakGuard: (gid, _) => gid == 'g-cloaked',
        );
        final res = await coord.verifyAndRecoverGroupMember(
          groupId: 'g-visible',
          ownerUserId: salmaId,
          memberUserId: aliceId,
          displayedX25519Fingerprint: aliceXFp,
          displayedEd25519Fingerprint: alice.edFp,
          chatRepository: ChatRepository(SupabaseService()),
        );
        expect(res.trustMarkSuppressed, isTrue);
        expect(await trustVerified(trust), isFalse);
        expect(
          await store.getQuarantinedCandidates(groupId: 'g-cloaked'),
          hasLength(1),
          reason: 'kandidat cloaked tidak diakui dari sesi ini',
        );
      },
    );

    test('kontrol sesi utama: trust tetap ditandai', () async {
      final alice = await aliceIdentity();
      final store = InMemorySenderKeyStore();
      await store.saveQuarantinedCandidate(candidate('g-visible', alice.edFp));
      final trust = E2eeKeyTrustService.forTesting();
      final coord = buildCoord(
        store: store,
        trust: trust,
        alice: alice,
        guestCloakGuard: (_, __) => false,
        isGuestChecker: () => false,
      );
      final res = await coord.verifyAndRecoverGroupMember(
        groupId: 'g-visible',
        ownerUserId: salmaId,
        memberUserId: aliceId,
        displayedX25519Fingerprint: aliceXFp,
        displayedEd25519Fingerprint: alice.edFp,
        chatRepository: ChatRepository(SupabaseService()),
      );
      expect(res.status, GroupKeyRecoveryStatus.appliedAndRecovered);
      expect(res.trustMarkSuppressed, isFalse);
      expect(await trustVerified(trust), isTrue);
    });

    test(
      'recoverSharedGroups guest grup terlihat saja: sukses tersuppress',
      () async {
        final alice = await aliceIdentity();
        final store = InMemorySenderKeyStore();
        await store.saveQuarantinedCandidate(
          candidate('g-visible', alice.edFp),
        );
        final trust = E2eeKeyTrustService.forTesting();
        final coord = buildCoord(
          store: store,
          trust: trust,
          alice: alice,
          guestCloakGuard: (_, __) => false,
          isGuestChecker: () => true,
          sharedGroupsFinder: (_, __) async => ['g-visible'],
        );
        final res = await coord.recoverSharedGroupsForVerifiedContact(
          ownerUserId: salmaId,
          peerUserId: aliceId,
          displayedX25519Fingerprint: aliceXFp,
          displayedEd25519Fingerprint: alice.edFp,
          chatRepository: ChatRepository(SupabaseService()),
        );
        expect(res.isSuccess, isTrue);
        expect(res.trustMarkSuppressed, isTrue);
        expect(
          await trustVerified(trust),
          isFalse,
          reason: 'pemanggil tidak boleh menandai trust sesudah hasil ini',
        );
      },
    );
  });

  group('C22 catch luar room + peerPub kosong', () {
    test('classifier bersama: error lolos transient bukan permanen', () {
      for (final e in <Object>[
        StateError('tak dikenal'),
        TimeoutException('t'),
        const SenderKeyStorageException('storage'),
        const GroupE2eeSignatureException('sig'),
      ]) {
        expect(
          DecryptFailureClassifier.sentinelForError(e),
          GroupE2eeService.pendingKeySentinel,
          reason: '$e',
        );
        expect(DecryptFailureClassifier.isPermanentError(e), isFalse);
      }
      const replay = GroupE2eeReplayOrMissingKeyException('replay');
      expect(
        DecryptFailureClassifier.sentinelForError(replay),
        GroupE2eeService.unrecoverableCounterSentinel,
      );
      expect(DecryptFailureClassifier.isPermanentError(replay), isTrue);
    });

    testWidgets('peerPub kosong 1:1 menampilkan banner belum terperiksa', (
      tester,
    ) async {
      E2eeService.instance.getPeerPublicKeysOverrideForTest =
          (_) async => (x25519PublicKey: null, ed25519IdentityKey: null);
      addTearDown(
        () => E2eeService.instance.getPeerPublicKeysOverrideForTest = null,
      );
      final harness = _Harness();
      await tester.pumpWidget(
        harness.build(
          const ChatScreen(
            chatId: _Harness.roomA,
            chatName: 'Kontak',
            chatAvatar: 'K',
            otherUserId: 'user_other',
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump(const Duration(seconds: 1));
      expect(
        find.byKey(const ValueKey('e2ee_key_changed_banner')),
        findsOneWidget,
        reason: 'peerPub kosong tidak diam-diam aman tanpa banner',
      );
      await tester.pumpWidget(harness.build(const SizedBox()));
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
    });
  });
}

// ── Harness ChatScreen nyata (pola r7_r9_slice_c) ──────────────────────────
class _FakeAuthRepository extends Fake implements AuthRepository {}

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier() : super(_FakeAuthRepository()) {
    state = AuthState(
      user: User(
        id: 'user_me',
        appMetadata: const {},
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: DateTime.utc(2026).toIso8601String(),
      ),
      profile: Profile(
        id: 'user_me',
        username: 'pengguna_test',
        fullName: 'Pengguna Test',
        displayName: 'Pengguna',
        email: 'test@example.com',
        pinHash: 'x',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      ),
      isPinSet: true,
      unlockMode: AuthUnlockMode.master,
    );
  }
}

class _FakeChatRoomsNotifier
    extends StateNotifier<AsyncValue<List<Map<String, dynamic>>>>
    implements ChatRoomsNotifier {
  _FakeChatRoomsNotifier() : super(const AsyncValue.data([]));
  @override
  Future<void> refreshRooms({bool forceLoading = false}) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingActions extends Fake implements ChatActionsNotifier {
  @override
  Future<void> hideMessageForMe(String messageId, {String? roomId}) async {}
  @override
  Future<void> markRoomRead(
    String roomId, {
    bool publishReceipt = true,
  }) async {}
  @override
  Future<void> stopLiveLocationShare({bool markEnded = true}) async {}
  @override
  Future<void> endLiveLocationMessage({
    required String messageId,
    required double latitude,
    required double longitude,
  }) async {}
  @override
  bool canEdit(Message message, {required bool isGuardianRoom}) => true;
  @override
  bool canForward(Message message, {bool forwardingProtectionActive = false}) =>
      true;
}

class _FakeCallRepository extends Fake implements CallRepository {
  @override
  Future<void> hideCalls(Set<String> callIds, {String? roomId}) async {}
}

class _FakeChatRepository extends Fake implements ChatRepository {
  @override
  Future<int> getRoomEncryptionVersion(String roomId) async => 0;
  @override
  Future<int> getRoomEncryptionVersionFresh(
    String roomId, {
    bool forceRefresh = true,
    bool failClosed = false,
  }) async => 0;
  @override
  Future<List<Map<String, dynamic>>> getRooms({
    void Function(List<Map<String, dynamic>>)? onInitialInboxReady,
  }) async => [];
  @override
  Future<List<Map<String, dynamic>>> getCachedRooms() async => [];
  @override
  Future<int> getRoomDisappearingHours(String roomId) async => 0;
  @override
  Future<int> getRoomDisappearingMinutes(String roomId) async => 0;
  @override
  Future<void> updateRoomDisappearingDuration(
    String roomId,
    int minutes,
  ) async {}
  @override
  Future<bool> getRoomBurnOnExit(String roomId) async => false;
  @override
  Future<Map<String, dynamic>?> getRoomScheduledWipe(String roomId) async =>
      null;
  @override
  Future<void> updateLastSeen() async {}
  @override
  Future<DateTime?> getLastSeen(String userId) async => null;
  @override
  Future<DateTime?> getOtherParticipantLastRead(String roomId) async => null;
  @override
  Future<DateTime?> getMyLastRead(String roomId) async => null;
  @override
  Future<Message?> ensureMessageLoaded(String roomId, String messageId) async =>
      null;
  @override
  Future<int> purgeExpiredMessages({String? targetRoomId}) async => 0;
  @override
  Future<void> markRoomRead(
    String roomId, {
    bool publishReceipt = true,
  }) async {}
  @override
  bool canForwardMessage(
    Message message, {
    bool forwardingProtectionActive = false,
  }) => true;
  @override
  bool canEditMessage(
    Message message, {
    required bool isGuardianRoom,
    DateTime? now,
  }) => true;
  @override
  String? getEditRestrictionReason(
    Message message, {
    required bool isGuardianRoom,
    DateTime? now,
  }) => null;
  @override
  Future<Map<String, dynamic>?> getGroupDetails(String roomId) async => null;
}

class _FakeChatThemeNotifier extends ChatThemeNotifier {
  _FakeChatThemeNotifier() {
    state = const AsyncValue.data(ChatThemePreference());
  }
}

class _FakeE2eeRoomStatusNotifier extends E2eeRoomStatusNotifier {
  _FakeE2eeRoomStatusNotifier(super.roomId) {
    state = E2eeRoomStatus.ready;
  }
  @override
  Future<void> initializeRoomSecurity({
    bool isGroup = false,
    int encryptionVersion = 0,
    String? peerUserId,
  }) async {
    state = E2eeRoomStatus.ready;
  }
}

class _Harness {
  static const roomA = 'room_slice_b_a';
  final autoLock = AutoLockController();
  final actions = _RecordingActions();
  final auth = _FakeAuthNotifier();
  late final ProviderContainer container = ProviderContainer(
    overrides: [
      authProvider.overrideWith((ref) => auth),
      autoLockControllerProvider.overrideWithValue(autoLock),
      chatActionsProvider.overrideWithValue(actions),
      chatRoomsProvider.overrideWith((ref) => _FakeChatRoomsNotifier()),
      callRepositoryProvider.overrideWithValue(_FakeCallRepository()),
      chatRepositoryProvider.overrideWithValue(_FakeChatRepository()),
      chatMessagesProvider(roomA).overrideWith(
        (ref) => Stream.value([
          Message(
            id: 'msg-$roomA',
            roomId: roomA,
            senderId: 'user_other',
            content: 'Halo',
            type: MessageType.text,
            createdAt: DateTime.now().toUtc(),
            updatedAt: DateTime.now().toUtc(),
          ),
        ]),
      ),
      roomScreenProtectionProvider(roomA).overrideWith(
        (ref) => Stream.value(const RoomScreenProtection.failClosed()),
      ),
      roomForwardingProtectionProvider(roomA).overrideWith(
        (ref) => Stream.value(const RoomForwardingProtection.failClosed()),
      ),
      e2eeRoomStatusProvider(roomA)
          .overrideWith((ref) => _FakeE2eeRoomStatusNotifier(roomA)),
      chatThemeProvider.overrideWith((ref) => _FakeChatThemeNotifier()),
      timeTickProvider.overrideWith((ref) => Stream.value(DateTime.now())),
    ],
  );

  Widget build(Widget child) {
    return UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: child),
    );
  }
}
