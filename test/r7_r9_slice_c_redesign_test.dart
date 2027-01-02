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
import 'package:mekaar_chat/data/models/room_participant_preferences.dart';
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
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/chat/providers/chat_draft_provider.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/providers/forwarding_protection_provider.dart';
import 'package:mekaar_chat/features/chat/providers/screen_protection_provider.dart';
import 'package:mekaar_chat/features/chat/screens/chat_screen.dart';
import 'package:mekaar_chat/features/chat/services/group_key_recovery_coordinator.dart';
import 'package:mekaar_chat/features/chat/services/quarantine_visibility.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthState;

/// Slice C desain ulang R7–R9 (C19–C22, C24): tes perilaku nyata.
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

  group('C19 cloaked sebagian', () {
    test('grup terlihat sukses + grup cloaked = bukan sukses penuh, '
        'trust tidak ditandai', () async {
      final alice = await aliceIdentity();
      final store = InMemorySenderKeyStore();
      await store.saveQuarantinedCandidate(candidate('g-cloaked', alice.edFp));
      final trust = E2eeKeyTrustService.forTesting();
      final coord = GroupKeyRecoveryCoordinator(
        keyTrustService: trust,
        groupE2eeService: GroupE2eeService(store: store),
        senderKeyStore: store,
        peerKeyFetcher: (_) async =>
            (x25519PublicKey: aliceXB64, ed25519IdentityKey: alice.edB64),
        activeMemberChecker: (_, __, ___) async => true,
        sharedGroupsFinder: (_, __) async => ['g-visible', 'g-cloaked'],
        skdmRequester:
            ({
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
        guestCloakGuard: (gid, _) => gid == 'g-cloaked',
        isDecoyChecker: () => false,
      );
      final res = await coord.recoverSharedGroupsForVerifiedContact(
        ownerUserId: salmaId,
        peerUserId: aliceId,
        displayedX25519Fingerprint: aliceXFp,
        displayedEd25519Fingerprint: alice.edFp,
        chatRepository: ChatRepository(SupabaseService()),
      );
      expect(res.isSuccess, isFalse);
      expect(res.status, GroupKeyRecoveryStatus.failed);
      expect(res.errorMessage, contains('1 dari 2'));
      final record = await trust.readRecordStrict(
        ownerUserId: salmaId,
        peerUserId: aliceId,
        namespace: KeyTrustNamespace.v1,
      );
      expect(
        record?.isVerified ?? false,
        isFalse,
        reason: 'trust global tidak mengakui kandidat cloaked',
      );
      // Kandidat cloaked utuh.
      expect(
        await store.getQuarantinedCandidates(groupId: 'g-cloaked'),
        hasLength(1),
      );
    });
  });

  group('C20 visibilitas karantina satu sumber', () {
    test('guest: grup terlihat tampil, grup cloaked tersaring', () async {
      final alice = await aliceIdentity();
      final store = InMemorySenderKeyStore();
      await store.saveQuarantinedCandidate(candidate('g-visible', alice.edFp));
      await store.saveQuarantinedCandidate(candidate('g-cloaked', alice.edFp));
      final vis = await QuarantineVisibility.load(
        senderId: aliceId,
        store: store,
        isDecoy: false,
        cloakedGroupIds: {'g-cloaked'},
      );
      expect(vis.hasAny, isTrue);
      expect(vis.candidates.single.groupId, 'g-visible');
      expect(vis.blocksDismiss, isTrue);
    });

    test('error storage = checkFailed fail-closed, bukan kosong', () async {
      final vis = await QuarantineVisibility.load(
        groupId: 'g1',
        store: _ThrowingQuarantineStore(),
        isDecoy: false,
      );
      expect(vis.checkFailed, isTrue);
      expect(vis.blocksDismiss, isTrue);
    });

    test('pengirim bukan peserta ikut dievaluasi; decoy menekan', () async {
      final alice = await aliceIdentity();
      final store = InMemorySenderKeyStore();
      await store.saveQuarantinedCandidate(candidate('g1', alice.edFp));
      final vis = await QuarantineVisibility.load(
        groupId: 'g1',
        store: store,
        isDecoy: false,
      );
      expect(
        vis.memberIdsToEvaluate(participantIds: ['bob'], ownerId: salmaId),
        containsAll(['bob', aliceId]),
      );
      final decoy = await QuarantineVisibility.load(
        groupId: 'g1',
        store: store,
        isDecoy: true,
      );
      expect(decoy.suppressed, isTrue);
      expect(decoy.blocksDismiss, isFalse);
    });
  });

  group('C21 tie-breaker & paginasi tanpa cap', () {
    test('created_at sama: pending ke-1001 terjangkau, tanpa cap 1000',
        () async {
      final senderStore = InMemorySenderKeyStore();
      final receiverStore = InMemorySenderKeyStore();
      final sender = GroupE2eeService(store: senderStore);
      final receiver = GroupE2eeService(store: receiverStore);
      await sender.generateSenderKey('g1', keyId: 1);
      final record = await sender.getOrGenerateOurSenderKey('g1');
      await receiver.registerSenderKeyState(
        groupId: 'g1',
        senderId: aliceId,
        keyId: 1,
        chainKey: record.chainKey,
        signingPublicKeyBytes: record.signingPublicKeyBytes,
        counter: 0,
      );
      final repo = ChatRepository(SupabaseService());
      repo.groupE2eeServiceOverrideForTest = receiver;
      final localLookupIds = <String>{};
      repo.loadLocalMessageOverrideForTest = (id) async {
        localLookupIds.add(id);
        return null;
      };
      repo.saveLocalMessageOverrideForTest = (_) async {};
      final ts = DateTime.utc(2027, 1, 2);
      final remote = <Message>[];
      for (var i = 0; i < 1001; i++) {
        final env = await sender.encryptGroupMessage(
          groupId: 'g1',
          senderId: aliceId,
          plaintext: 'pesan $i',
        );
        remote.add(
          Message(
            id: 'm${i.toString().padLeft(4, '0')}',
            roomId: 'g1',
            senderId: aliceId,
            content: env.toJsonString(),
            type: MessageType.text,
            isEncrypted: true,
            createdAt: ts,
            updatedAt: ts,
          ),
        );
      }
      final res = await repo.retryTargetedGroupMessages(
        roomId: 'g1',
        senderId: aliceId,
        keyId: 1,
        offPoolMessageFetcherForTest:
            ({required roomId, required senderId}) async =>
                remote.reversed.toList(),
      );
      expect(res.recoveredCount, 1001,
          reason: 'pending di luar 1000 pertama tetap terjangkau');
      expect(res.remainingFailedCount, 0);
      expect(res.fetchFailed, isFalse,
          reason: 'tidak ada pemotongan yang disembunyikan');
      expect(localLookupIds.length, 1001);
    });
  });

  group('C22 classifier transient bersama', () {
    test('signature/generik/storage/timeout pending, replay terminal', () {
      for (final e in <Object>[
        const GroupE2eeSignatureException('sig'),
        const SenderKeyStorageException('storage'),
        TimeoutException('t'),
        StateError('tak dikenal'),
      ]) {
        expect(
          DecryptFailureClassifier.classify(e),
          DecryptFailureDisposition.pendingTransient,
          reason: '$e',
        );
        expect(
          DecryptFailureClassifier.sentinelFor(
            DecryptFailureClassifier.classify(e),
          ),
          GroupE2eeService.pendingKeySentinel,
        );
      }
      expect(
        DecryptFailureClassifier.classify(
          const GroupE2eeReplayOrMissingKeyException('replay'),
        ),
        DecryptFailureDisposition.unrecoverableCounter,
      );
      expect(
        DecryptFailureClassifier.needsKeyRequest(
          const GroupE2eeSignatureException('sig'),
        ),
        isTrue,
      );
    });

    test(
      'signature-failure keanggotaan null mendaftar pending durabel',
      () async {
        final store = InMemorySenderKeyStore();
        final service = GroupKeyDistributionService(senderKeyStore: store);
        service.membershipRowsFetcherForTest = (_, __, ___) async => [];
        final sent = await service.requestSenderKeyOnSignatureFailure(
          groupId: 'g1',
          currentUserId: salmaId,
          targetSenderId: aliceId,
          keyId: 1,
        );
        expect(sent, isFalse);
        final due = await store.getDuePendingKeyRequests(
          now: DateTime.now().toUtc().add(const Duration(minutes: 1)),
        );
        expect(due, hasLength(1));
        expect(due.single.groupId, 'g1');
        expect(due.single.senderId, aliceId);
      },
    );

    test('error tulis trust dilempar, tidak ditelan', () async {
      final trust = E2eeKeyTrustService.forTesting(
        secureStorage: _ThrowingWriteStorage(),
      );
      await expectLater(
        trust.evaluatePeerFingerprint(
          ownerUserId: salmaId,
          peerUserId: aliceId,
          currentFingerprint: aliceXFp,
        ),
        throwsStateError,
      );
    });
  });

  group('C24 ChatScreen nyata', () {
    testWidgets('dispose terkunci: draf+mark-read ditunda sampai unlock', (
      tester,
    ) async {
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
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(find.byType(TextField).first, 'draf terkunci');
      await tester.pump();
      harness.autoLock.markPinScreenActive(true);
      await tester.pumpWidget(harness.build(const SizedBox()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        harness.actions.markedRead,
        isEmpty,
        reason: 'mark-read tidak jalan saat terkunci',
      );
      harness.autoLock.markAppUnlocked(container: harness.container);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        harness.container.read(chatDraftsProvider)[_Harness.roomA]?.content,
        'draf terkunci',
      );
      expect(harness.actions.markedRead, [_Harness.roomA]);
      harness.autoLock.markPinScreenActive(true);
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('sesi berganti saat tertunda: listener lepas, tidak flush', (
      tester,
    ) async {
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
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(find.byType(TextField).first, 'draf sesi lama');
      await tester.pump();
      harness.container
          .read(pendingHiddenMessagesProvider(_Harness.roomA).notifier)
          .state = {
        'm1',
      };
      harness.autoLock.markPinScreenActive(true);
      await tester.pumpWidget(harness.build(const SizedBox()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      // Sesi berganti (user lain) sebelum unlock.
      harness.auth.state = AuthState(
        user: User(
          id: 'user_lain',
          appMetadata: const {},
          userMetadata: const {},
          aud: 'authenticated',
          createdAt: DateTime.utc(2026).toIso8601String(),
        ),
        isPinSet: true,
        unlockMode: AuthUnlockMode.master,
      );
      await tester.pump();
      harness.autoLock.markAppUnlocked(container: harness.container);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(harness.actions.hidden, isEmpty);
      expect(harness.actions.markedRead, isEmpty);
      expect(
        harness.container.read(pendingHiddenMessagesProvider(_Harness.roomA)),
        isEmpty,
        reason: 'pending tangkapan dibersihkan tanpa commit',
      );
      harness.autoLock.markPinScreenActive(true);
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
    });

    testWidgets('ganti chatId menyimpan draf+pending room lama', (
      tester,
    ) async {
      final harness = _Harness();
      await tester.pumpWidget(
        harness.build(
          const ChatScreen(
            chatId: _Harness.roomA,
            chatName: 'Kontak A',
            chatAvatar: 'A',
            otherUserId: 'user_other',
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(find.byType(TextField).first, 'draf room A');
      await tester.pump();
      harness.container
          .read(pendingHiddenMessagesProvider(_Harness.roomA).notifier)
          .state = {
        'm-lama',
      };
      await tester.pumpWidget(
        harness.build(
          const ChatScreen(
            chatId: _Harness.roomB,
            chatName: 'Kontak B',
            chatAvatar: 'B',
            otherUserId: 'user_other2',
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        harness.container.read(chatDraftsProvider)[_Harness.roomA]?.content,
        'draf room A',
      );
      expect(harness.actions.hidden, ['m-lama']);
      expect(
        harness.container.read(chatDraftsProvider)[_Harness.roomB]?.content,
        isNot('draf room A'),
        reason: 'teks room lama tidak tertulis ke room baru',
      );
      expect(harness.container.read(activeRoomIdProvider), _Harness.roomB);
      await tester.pumpWidget(harness.build(const SizedBox()));
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
    });

    testWidgets('C24: State dipakai ulang room lain — controller membakar '
        'room lama dan memuat pengaturan room aktif', (tester) async {
      final harness = _Harness();
      harness.repo.disappearingByRoom[_Harness.roomA] = 60;
      harness.repo.disappearingByRoom[_Harness.roomB] = 30;
      harness.repo.burnByRoom[_Harness.roomA] = true;
      harness.repo.burnByRoom[_Harness.roomB] = false;
      await tester.pumpWidget(
        harness.build(
          const ChatScreen(
            chatId: _Harness.roomA,
            chatName: 'Kontak A',
            chatAvatar: 'A',
            otherUserId: 'user_other',
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(harness.repo.privacyLoadRooms, contains(_Harness.roomA));
      harness.repo.privacyLoadRooms.clear();
      harness.repo.purgeRooms.clear();

      await tester.pumpWidget(
        harness.build(
          const ChatScreen(
            chatId: _Harness.roomB,
            chatName: 'Kontak B',
            chatAvatar: 'B',
            otherUserId: 'user_other2',
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        harness.repo.burnRooms,
        [_Harness.roomA],
        reason: 'burn-on-exit room lama dieksekusi untuk room lama',
      );
      expect(
        harness.repo.privacyLoadRooms,
        contains(_Harness.roomB),
        reason: 'pengaturan room aktif dimuat, bukan room awal',
      );
      expect(
        harness.repo.purgeRooms,
        isNot(contains(_Harness.roomA)),
        reason: 'purge tidak bermutasi room lama dari room baru',
      );
      await tester.pumpWidget(harness.build(const SizedBox()));
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
    });
  });
}

class _ThrowingQuarantineStore extends InMemorySenderKeyStore {
  @override
  Future<List<QuarantinedSkdmCandidate>> getQuarantinedCandidates({
    String? groupId,
    String? senderId,
    int? keyId,
    DateTime? now,
  }) async => throw const SenderKeyStorageException('storage down');
}

class _ThrowingWriteStorage extends FlutterSecureStorage {
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => null;

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => throw StateError('write down');
}

// ── Harness ChatScreen nyata (pola r7_r9) ───────────────────────────────────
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
  final List<String> hidden = [];
  final List<String> markedRead = [];
  @override
  Future<void> hideMessageForMe(String messageId, {String? roomId}) async {
    hidden.add(messageId);
  }

  @override
  Future<void> markRoomRead(String roomId, {bool publishReceipt = true}) async {
    markedRead.add(roomId);
  }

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
  final Map<String, int> disappearingByRoom = {};
  final Map<String, bool> burnByRoom = {};
  final List<String> privacyLoadRooms = [];
  final List<String> purgeRooms = [];
  final List<String> burnRooms = [];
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
  Future<int> getRoomDisappearingMinutes(String roomId) async {
    privacyLoadRooms.add(roomId);
    return disappearingByRoom[roomId] ?? 0;
  }
  @override
  Future<void> updateRoomDisappearingDuration(
    String roomId,
    int minutes,
  ) async {}
  @override
  Future<bool> getRoomBurnOnExit(String roomId) async =>
      burnByRoom[roomId] ?? false;
  @override
  Future<RoomDeletionOutcome> executeRoomBurnOnExit(
    String roomId, {
    Future<void> Function(String roomId)? rpcOverride,
  }) async {
    burnRooms.add(roomId);
    return RoomDeletionOutcome.completed;
  }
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
  Future<int> purgeExpiredMessages({String? targetRoomId}) async {
    if (targetRoomId != null) purgeRooms.add(targetRoomId);
    return 0;
  }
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
  @override
  Future<RoomParticipantPreferences?> getRoomPreferences(
    String roomId,
  ) async => null;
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
  static const roomA = 'room_slice_c_a';
  static const roomB = 'room_slice_c_b';
  final repo = _FakeChatRepository();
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
      chatRepositoryProvider.overrideWithValue(repo),
      for (final roomId in [roomA, roomB]) ...[
        chatMessagesProvider(roomId).overrideWith(
          (ref) => Stream.value([
            Message(
              id: 'msg-$roomId',
              roomId: roomId,
              senderId: 'user_other',
              content: 'Halo',
              type: MessageType.text,
              createdAt: DateTime.now().toUtc(),
              updatedAt: DateTime.now().toUtc(),
            ),
          ]),
        ),
        roomScreenProtectionProvider(roomId).overrideWith(
          (ref) => Stream.value(const RoomScreenProtection.failClosed()),
        ),
        roomForwardingProtectionProvider(roomId).overrideWith(
          (ref) => Stream.value(const RoomForwardingProtection.failClosed()),
        ),
        e2eeRoomStatusProvider(
          roomId,
        ).overrideWith((ref) => _FakeE2eeRoomStatusNotifier(roomId)),
      ],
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
