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
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthState;

/// C19–C24 (R7–R9): tes perilaku nyata untuk baris gagal verifikasi e0cae27a.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  const groupId = 'g-r79';
  const aliceId = 'alice';
  const salmaId = 'salma';
  final aliceXB64 = base64Encode(List<int>.filled(32, 7));
  final aliceXFp = E2eeService.getPublicKeyFingerprint(aliceXB64);

  Future<({String edB64, String edFp, SimpleKeyPair idKey})>
      aliceIdentity() async {
    final idKey = await Ed25519().newKeyPair();
    final edB64 = base64Encode((await idKey.extractPublicKey()).bytes);
    return (
      edB64: edB64,
      edFp: E2eeService.getPublicKeyFingerprint(edB64),
      idKey: idKey,
    );
  }

  GroupKeyRecoveryCoordinator coordinator({
    required String edB64,
    required SenderKeyStore store,
    GroupE2eeService? groupE2ee,
    Future<bool> Function(String, String, String)? activeChecker,
    Future<List<String>> Function(String, String)? sharedFinder,
    TargetedRetryRunner? retryRunner,
  }) {
    return GroupKeyRecoveryCoordinator(
      keyTrustService: E2eeKeyTrustService.forTesting(),
      groupE2eeService: groupE2ee ?? GroupE2eeService(store: store),
      senderKeyStore: store,
      peerKeyFetcher: (_) async =>
          (x25519PublicKey: aliceXB64, ed25519IdentityKey: edB64),
      activeMemberChecker:
          activeChecker ?? (_, __, ___) async => true,
      sharedGroupsFinder: sharedFinder,
      skdmRequester: ({
        required groupId,
        required currentUserId,
        required targetSenderId,
        required keyId,
      }) async {},
      targetedRetryRunner: retryRunner ??
          ({required roomId, required senderId, keyId}) async => (
                recoveredCount: 0,
                unrecoverableCounterCount: 0,
                remainingFailedCount: 0,
                fetchFailed: false,
              ),
    );
  }

  group('C19 fetchFailed karantina & agregasi', () {
    test('karantina fetchFailed bukan sukses', () async {
      final alice = await aliceIdentity();
      final store = InMemorySenderKeyStore();
      await store.saveQuarantinedCandidate(QuarantinedSkdmCandidate(
        groupId: groupId,
        senderId: aliceId,
        keyId: 1,
        chainKey: List<int>.filled(32, 3),
        signingPublicKeyBytes: List<int>.filled(32, 4),
        counter: 0,
        identityEd25519Fingerprint: alice.edFp,
        receivedAtUtc: DateTime.utc(2027, 1, 2),
        expiresAtUtc: DateTime.utc(2027, 2, 2),
      ));
      final coord = coordinator(
        edB64: alice.edB64,
        store: store,
        retryRunner: ({required roomId, required senderId, keyId}) async => (
          recoveredCount: 0,
          unrecoverableCounterCount: 0,
          remainingFailedCount: 2,
          fetchFailed: true,
        ),
      );
      final res = await coord.verifyAndRecoverGroupMember(
        groupId: groupId,
        ownerUserId: salmaId,
        memberUserId: aliceId,
        displayedX25519Fingerprint: aliceXFp,
        displayedEd25519Fingerprint: alice.edFp,
        chatRepository: ChatRepository(SupabaseService()),
      );
      expect(res.isSuccess, isFalse);
      expect(res.status, GroupKeyRecoveryStatus.failed);
      expect(res.appliedKeyIds, [1]);
      expect(res.remainingFailedCount, 2);
    });

    test('agregasi semua grup bukan anggota bukan sukses', () async {
      final alice = await aliceIdentity();
      final coord = coordinator(
        edB64: alice.edB64,
        store: InMemorySenderKeyStore(),
        activeChecker: (_, __, ___) async => false,
        sharedFinder: (_, __) async => ['g1', 'g2'],
      );
      final res = await coord.recoverSharedGroupsForVerifiedContact(
        ownerUserId: salmaId,
        peerUserId: aliceId,
        displayedX25519Fingerprint: aliceXFp,
        displayedEd25519Fingerprint: alice.edFp,
        chatRepository: ChatRepository(SupabaseService()),
      );
      expect(res.isSuccess, isFalse);
      expect(res.status, GroupKeyRecoveryStatus.notActiveMember);
    });

    test('agregasi sebagian gagal bukan sukses', () async {
      final alice = await aliceIdentity();
      final coord = coordinator(
        edB64: alice.edB64,
        store: InMemorySenderKeyStore(),
        activeChecker: (gid, _, __) async => gid == 'g1',
        sharedFinder: (_, __) async => ['g1', 'g2'],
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
      expect(res.errorMessage, contains('Sebagian grup'));
    });

    test('error storage karantina transient bukan tidak-ada-kandidat',
        () async {
      final alice = await aliceIdentity();
      final coord = coordinator(
        edB64: alice.edB64,
        store: _ThrowingQuarantineStore(),
      );
      final res = await coord.verifyAndRecoverGroupMember(
        groupId: groupId,
        ownerUserId: salmaId,
        memberUserId: aliceId,
        displayedX25519Fingerprint: aliceXFp,
        displayedEd25519Fingerprint: alice.edFp,
        chatRepository: ChatRepository(SupabaseService()),
      );
      expect(res.isSuccess, isFalse);
      expect(res.errorMessage, contains('penyimpanan'));
    });
  });

  group('C21 retry luar pool', () {
    Future<({ChatRepository repo, GroupE2eeService sender})> setupRetry(
        int count) async {
      final senderStore = InMemorySenderKeyStore();
      final receiverStore = InMemorySenderKeyStore();
      final sender = GroupE2eeService(store: senderStore);
      final receiver = GroupE2eeService(store: receiverStore);
      await sender.generateSenderKey(groupId, keyId: 1);
      final record = await sender.getOrGenerateOurSenderKey(groupId);
      await receiver.registerSenderKeyState(
        groupId: groupId,
        senderId: aliceId,
        keyId: 1,
        chainKey: record.chainKey,
        signingPublicKeyBytes: record.signingPublicKeyBytes,
        counter: 0,
      );
      final repo = ChatRepository(SupabaseService());
      repo.groupE2eeServiceOverrideForTest = receiver;
      repo.loadLocalMessageOverrideForTest = (_) async => null;
      repo.saveLocalMessageOverrideForTest = (_) async {};
      return (repo: repo, sender: sender);
    }

    Message msg(String id, String content, int minute) => Message(
          id: id,
          roomId: groupId,
          senderId: aliceId,
          content: content,
          type: MessageType.text,
          isEncrypted: true,
          createdAt: DateTime.utc(2027, 1, 2, 0, minute),
          updatedAt: DateTime.utc(2027, 1, 2, 0, minute),
        );

    test('pool hadir tetap retry pesan luar pool', () async {
      final setup = await setupRetry(2);
      final env0 = await setup.sender.encryptGroupMessage(
          groupId: groupId, senderId: aliceId, plaintext: 'dalam pool');
      final env1 = await setup.sender.encryptGroupMessage(
          groupId: groupId, senderId: aliceId, plaintext: 'luar pool');
      final pool = <String, Message>{
        'm0': msg('m0', GroupE2eeService.pendingKeySentinel, 0),
      };
      setup.repo.registerActiveRoomPoolForTest(groupId, pool);
      final res = await setup.repo.retryTargetedGroupMessages(
        roomId: groupId,
        senderId: aliceId,
        keyId: 1,
        offPoolMessageFetcherForTest: ({required roomId, required senderId}) async =>
            [msg('m0', env0.toJsonString(), 0), msg('m1', env1.toJsonString(), 1)],
      );
      expect(res.fetchFailed, isFalse);
      expect(res.recoveredCount, 2);
      expect(pool['m0']!.content, 'dalam pool');
    });

    test('pool kosong fetch gagal bukan sukses 0/0/0', () async {
      final setup = await setupRetry(0);
      setup.repo.registerActiveRoomPoolForTest(groupId, {});
      final res = await setup.repo.retryTargetedGroupMessages(
        roomId: groupId,
        senderId: aliceId,
        offPoolMessageFetcherForTest: ({required roomId, required senderId}) async =>
            throw StateError('network'),
      );
      expect(res.fetchFailed, isTrue);
      expect(res.recoveredCount, 0);
    });

    test('pending ke-101+ terjangkau (tanpa cap 100)', () async {
      final setup = await setupRetry(150);
      final remote = <Message>[];
      for (var i = 0; i < 150; i++) {
        final env = await setup.sender.encryptGroupMessage(
            groupId: groupId, senderId: aliceId, plaintext: 'pesan $i');
        remote.add(Message(
          id: 'm$i',
          roomId: groupId,
          senderId: aliceId,
          content: env.toJsonString(),
          type: MessageType.text,
          isEncrypted: true,
          createdAt: DateTime.utc(2027, 1, 2).add(Duration(minutes: i)),
          updatedAt: DateTime.utc(2027, 1, 2).add(Duration(minutes: i)),
        ));
      }
      final res = await setup.repo.retryTargetedGroupMessages(
        roomId: groupId,
        senderId: aliceId,
        keyId: 1,
        offPoolMessageFetcherForTest: ({required roomId, required senderId}) async =>
            remote,
      );
      expect(res.fetchFailed, isFalse);
      expect(res.recoveredCount, 150);
      expect(res.remainingFailedCount, 0);
    });
  });

  group('C22 transient & nol anggota', () {
    test('nol baris anggota = transient null', () {
      expect(
        GroupKeyDistributionService.classifyActiveMembershipRows(
            rows: const [], senderId: aliceId, currentUserId: salmaId),
        isNull,
      );
      expect(
        ChatRepository.classifyActiveGroupMemberRows(
            rows: const [], currentUserId: salmaId, peerUserId: aliceId),
        isNull,
      );
    });

    test('error storage dekripsi bertipe transient', () async {
      final sender = GroupE2eeService(store: InMemorySenderKeyStore());
      await sender.generateSenderKey(groupId, keyId: 1);
      final env = await sender.encryptGroupMessage(
          groupId: groupId, senderId: aliceId, plaintext: 'halo');
      final receiver = GroupE2eeService(store: _ThrowingStateStore());
      await expectLater(
        receiver.decryptGroupMessage(
            groupId: groupId, senderId: aliceId, envelope: env),
        throwsA(isA<SenderKeyStorageException>()),
      );
    });
  });

  group('C23 lock timeout mutual exclusion', () {
    test('lock distribusi: timeout operasi tidak melepas lock', () async {
      final service = GroupKeyDistributionService(
        senderKeyStore: InMemorySenderKeyStore(),
      );
      final gate = Completer<void>();
      final order = <String>[];
      final first = service.runSenderKeyGroupSerialized(
        'g-lock',
        () async {
          order.add('first-start');
          await gate.future;
          order.add('first-end');
          return 1;
        },
        operationTimeout: const Duration(milliseconds: 50),
      );
      await expectLater(first, throwsA(isA<TimeoutException>()));
      // Aksi lama masih berjalan: pemegang berikutnya tidak boleh masuk.
      await expectLater(
        service.runSenderKeyGroupSerialized(
          'g-lock',
          () async {
            order.add('second');
            return 2;
          },
          acquireTimeout: const Duration(milliseconds: 50),
          operationTimeout: const Duration(seconds: 5),
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(order, ['first-start']);
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final third = await service.runSenderKeyGroupSerialized(
        'g-lock',
        () async {
          order.add('third');
          return 3;
        },
        acquireTimeout: const Duration(seconds: 5),
      );
      expect(third, 3);
      expect(order, ['first-start', 'first-end', 'third']);
    });

    test('lock rantai: timeout tidak melepas, antrean tidak beku', () async {
      final engine = GroupE2eeService(store: InMemorySenderKeyStore());
      engine.lockTimeoutOverride = const Duration(milliseconds: 50);
      final gate = Completer<void>();
      final order = <String>[];
      final first = engine.runWithChainLockForTest('dec:g:a:1', () async {
        order.add('first-start');
        await gate.future;
        order.add('first-end');
      });
      await expectLater(first, throwsA(isA<TimeoutException>()));
      await expectLater(
        engine.runWithChainLockForTest('dec:g:a:1', () async {
          order.add('second');
        }),
        throwsA(isA<TimeoutException>()),
      );
      expect(order, ['first-start']);
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      engine.lockTimeoutOverride = const Duration(seconds: 5);
      await engine.runWithChainLockForTest('dec:g:a:1', () async {
        order.add('third');
      });
      expect(order, ['first-start', 'first-end', 'third']);
    });

    test('aksi throw sinkron tidak membekukan lock', () async {
      final service = GroupKeyDistributionService(
        senderKeyStore: InMemorySenderKeyStore(),
      );
      await expectLater(
        service.runSenderKeyGroupSerialized<int>(
          'g-sync-throw',
          () => throw StateError('boom'),
        ),
        throwsStateError,
      );
      expect(
        await service.runSenderKeyGroupSerialized(
            'g-sync-throw', () async => 'bebas'),
        'bebas',
      );
      final engine = GroupE2eeService(store: InMemorySenderKeyStore());
      await expectLater(
        engine.runWithChainLockForTest<int>(
            'dec:g:a:1', () => throw StateError('boom')),
        throwsStateError,
      );
      expect(
        await engine.runWithChainLockForTest('dec:g:a:1', () async => 'bebas'),
        'bebas',
      );
    });

    test('waiter timeout lalu holder lepas: antrean tetap hidup', () async {
      final service = GroupKeyDistributionService(
        senderKeyStore: InMemorySenderKeyStore(),
      );
      final gate = Completer<void>();
      final holder = service.runSenderKeyGroupSerialized(
        'g-race',
        () async {
          await gate.future;
          return 'holder';
        },
        operationTimeout: const Duration(seconds: 5),
      );
      await expectLater(
        service.runSenderKeyGroupSerialized(
          'g-race',
          () async => 'waiter',
          acquireTimeout: const Duration(milliseconds: 30),
        ),
        throwsA(isA<TimeoutException>()),
      );
      gate.complete();
      expect(await holder, 'holder');
      expect(
        await service.runSenderKeyGroupSerialized('g-race', () async => 'next',
            acquireTimeout: const Duration(seconds: 5)),
        'next',
      );
    });
  });

  group('C24 ChatScreen nyata', () {
    testWidgets('dispose berdraf menyimpan draf & membersihkan activeRoom',
        (tester) async {
      final harness = _Harness();
      await tester.pumpWidget(harness.build(
        const ChatScreen(
          chatId: _Harness.roomId,
          chatName: 'Kontak',
          chatAvatar: 'K',
          otherUserId: 'user_other',
        ),
      ));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(find.byType(TextField).first, 'draf nyata');
      await tester.pump();
      await tester.pumpWidget(harness.build(const SizedBox()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        harness.container.read(chatDraftsProvider)[_Harness.roomId]?.content,
        'draf nyata',
      );
      expect(harness.container.read(activeRoomIdProvider), isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'pending-hidden dispose terkunci commit sesudah unlock sesi sama',
        (tester) async {
      final harness = _Harness();
      await tester.pumpWidget(harness.build(
        const ChatScreen(
          chatId: _Harness.roomId,
          chatName: 'Kontak',
          chatAvatar: 'K',
          otherUserId: 'user_other',
        ),
      ));
      await tester.pump(const Duration(milliseconds: 300));
      harness.container
          .read(pendingHiddenMessagesProvider(_Harness.roomId).notifier)
          .state = {'m1'};
      harness.autoLock.markPinScreenActive(true);
      await tester.pumpWidget(harness.build(const SizedBox()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      // Terkunci: belum commit, pending tidak hilang.
      expect(harness.actions.hidden, isEmpty);
      expect(
        harness.container
            .read(pendingHiddenMessagesProvider(_Harness.roomId)),
        contains('m1'),
      );
      // Pending sesi baru sesudah dispose harus selamat.
      harness.container
          .read(pendingHiddenMessagesProvider(_Harness.roomId).notifier)
          .state = {'m1', 'm2-baru'};
      harness.autoLock.markAppUnlocked(container: harness.container);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(harness.actions.hidden, ['m1']);
      expect(
        harness.container
            .read(pendingHiddenMessagesProvider(_Harness.roomId)),
        {'m2-baru'},
      );
      // Batalkan timer idle yang dimulai markAppUnlocked.
      harness.autoLock.markPinScreenActive(true);
      await tester.pump();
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
  }) async =>
      throw const SenderKeyStorageException('storage down');
}

class _ThrowingStateStore extends InMemorySenderKeyStore {
  @override
  Future<SenderKeyState?> getSenderState(
          String groupId, String senderId, int keyId) async =>
      throw const SenderKeyStorageException('storage down');
}

// ── Harness ChatScreen nyata (pola smoke test) ──────────────────────────────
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
  @override
  Future<void> hideMessageForMe(String messageId, {String? roomId}) async {
    hidden.add(messageId);
  }

  @override
  Future<void> markRoomRead(String roomId,
      {bool publishReceipt = true}) async {}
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
  Future<int> getRoomEncryptionVersionFresh(String roomId,
          {bool forceRefresh = true, bool failClosed = false}) async =>
      0;
  @override
  Future<List<Map<String, dynamic>>> getRooms(
          {void Function(List<Map<String, dynamic>>)? onInitialInboxReady}) async =>
      [];
  @override
  Future<List<Map<String, dynamic>>> getCachedRooms() async => [];
  @override
  Future<int> getRoomDisappearingHours(String roomId) async => 0;
  @override
  Future<int> getRoomDisappearingMinutes(String roomId) async => 0;
  @override
  Future<void> updateRoomDisappearingDuration(String roomId, int minutes) async {}
  @override
  Future<bool> getRoomBurnOnExit(String roomId) async => false;
  @override
  Future<Map<String, dynamic>?> getRoomScheduledWipe(String roomId) async => null;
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
  Future<void> markRoomRead(String roomId,
      {bool publishReceipt = true}) async {}
  @override
  bool canForwardMessage(Message message,
          {bool forwardingProtectionActive = false}) =>
      true;
  @override
  bool canEditMessage(Message message,
          {required bool isGuardianRoom, DateTime? now}) =>
      true;
  @override
  String? getEditRestrictionReason(Message message,
          {required bool isGuardianRoom, DateTime? now}) =>
      null;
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
  static const roomId = 'room_r79';
  final autoLock = AutoLockController();
  final actions = _RecordingActions();
  late final ProviderContainer container = ProviderContainer(
    overrides: [
      authProvider.overrideWith((ref) => _FakeAuthNotifier()),
      autoLockControllerProvider.overrideWithValue(autoLock),
      chatActionsProvider.overrideWithValue(actions),
      chatRoomsProvider.overrideWith((ref) => _FakeChatRoomsNotifier()),
      callRepositoryProvider.overrideWithValue(_FakeCallRepository()),
      chatRepositoryProvider.overrideWithValue(_FakeChatRepository()),
      chatMessagesProvider(roomId).overrideWith(
        (ref) => Stream.value([
          Message(
            id: 'msg1',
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
      chatThemeProvider.overrideWith((ref) => _FakeChatThemeNotifier()),
      e2eeRoomStatusProvider(roomId)
          .overrideWith((ref) => _FakeE2eeRoomStatusNotifier(roomId)),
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
