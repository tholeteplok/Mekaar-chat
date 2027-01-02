import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/group_sender_key_models.dart';
import 'package:mekaar_chat/data/models/group_skdm_models.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/pending_key_outcome_classifier.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSupabaseService extends Fake implements SupabaseService {
  _FakeSupabaseService(this.uid);
  final String uid;
  @override
  String? get currentUserId => uid;
}

class _MemoryChatRepo extends ChatRepository {
  _MemoryChatRepo() : super(_FakeSupabaseService('me'));

  final List<({String roomId, String content})> sent = [];

  @override
  Future<Message> sendMessage(
    String roomId,
    String content, {
    String? mediaUrl,
    MessageType type = MessageType.text,
    bool isViewOnce = false,
    String? replyToId,
    DateTime? autoDeleteAt,
    bool isGroup = false,
    bool isForwarded = false,
  }) async {
    sent.add((roomId: roomId, content: content));
    final now = DateTime.now().toUtc();
    return Message(
      id: 'msg-${sent.length}',
      roomId: roomId,
      senderId: 'me',
      content: content,
      type: type,
      createdAt: now,
      updatedAt: now,
      isEncrypted: true,
    );
  }

  @override
  Future<String> createRoom(
    String otherUserId,
    String type, {
    bool screenshotProtectionEnabled = true,
  }) async => 'dm-$otherUserId';
}

class _StaleIntentStore extends InMemorySenderKeyStore {
  @override
  Future<void> recordDistributionIntent(
    String groupId,
    int keyId,
    Iterable<String> memberIds, {
    required List<int> expectedSigningPublicKeyBytes,
  }) async {
    throw SenderKeyStaleEpochException('epoch basi uji');
  }
}

GroupKeyDistributionService _dist({
  required SenderKeyStore store,
  required _MemoryChatRepo repo,
  Future<bool> Function(String, String, String)? membershipVerifier,
}) {
  final e2ee = GroupE2eeService(store: store);
  return GroupKeyDistributionService(
    senderKeyStore: store,
    groupE2eeService: e2ee,
    chatRepository: repo,
    membershipVerifier: membershipVerifier ?? (_, _, _) async => true,
  )..identityKeyPublisherOverrideForTest = (_, _) async => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await NewDeviceCleanSlateService.instance.writeDecision(
      userId: 'me',
      decision: CleanSlateDecision.notNeeded,
    );
  });

  group('C10 cache versi room', () {
    test('cache 0 tidak menimpa lantai v2 dan res null fail-closed', () async {
      final repo = ChatRepository(_FakeSupabaseService('me'));
      repo.markRoomKnownV2OrHigherForTest('grp-v2');
      repo.roomEncryptionVersionFetcherForTest = (_) async => 0;
      expect(
        await repo.getRoomEncryptionVersionFresh(
          'grp-v2',
          forceRefresh: true,
          failClosed: true,
        ),
        2,
      );
      // Cache segar berikutnya tetap lantai, bukan 0.
      expect(await repo.getRoomEncryptionVersion('grp-v2'), 2);

      repo.roomEncryptionVersionFetcherForTest = (_) async => null;
      expect(
        await repo.getRoomEncryptionVersionFresh(
          'grp-v2',
          forceRefresh: true,
          failClosed: true,
        ),
        2,
      );

      // Room tak dikenal + baris absen + failClosed = tahan, bukan 0.
      await expectLater(
        repo.getRoomEncryptionVersionFresh(
          'grp-unknown',
          forceRefresh: true,
          failClosed: true,
        ),
        throwsStateError,
      );

      // Error fetch + failClosed tanpa cache = tahan.
      repo.roomEncryptionVersionFetcherForTest = (_) async =>
          throw Exception('network');
      await expectLater(
        repo.getRoomEncryptionVersionFresh(
          'grp-unknown2',
          forceRefresh: true,
          failClosed: true,
        ),
        throwsException,
      );
    });

    test(
      'penurunan sah ke 1 membersihkan lantai dan revalidasi segar',
      () async {
        final repo = ChatRepository(_FakeSupabaseService('me'));
        var version = 2;
        repo.roomEncryptionVersionFetcherForTest = (_) async => version;
        expect(
          await repo.getRoomEncryptionVersionFresh(
            'grp-x',
            forceRefresh: true,
            failClosed: true,
          ),
          2,
        );
        version = 1; // migrasi 206 grup terdampar
        expect(
          await repo.getRoomEncryptionVersionFresh(
            'grp-x',
            forceRefresh: true,
            failClosed: true,
          ),
          1,
        );
        version = 0;
        expect(
          await repo.getRoomEncryptionVersionFresh(
            'grp-x',
            forceRefresh: true,
            failClosed: true,
          ),
          0,
        );
      },
    );

    test('C11 regresi: kirim grup v2 ditahan pra-insert', () async {
      final repo = ChatRepository(_FakeSupabaseService('me'));
      repo.roomEncryptionVersionFetcherForTest = (_) async => 2;
      await expectLater(
        repo.sendMessage('grp-v2', 'halo', isGroup: true),
        throwsA(
          isA<ProtocolV2DowngradeBlockedException>().having(
            (e) => e.reason,
            'reason',
            ProtocolV2SendBlockReason.groupV2Unsupported,
          ),
        ),
      );
    });
  });

  group('C13 sebab distribusi spesifik', () {
    test(
      'anggota ditolak keanggotaan disebut nama+sebab, coba lagi sukses',
      () async {
        final store = InMemorySenderKeyStore();
        final repo = _MemoryChatRepo();
        var memberActive = false;
        final dist = _dist(
          store: store,
          repo: repo,
          membershipVerifier: (_, _, _) async => memberActive,
        );
        await GroupE2eeService(
          store: store,
        ).generateSenderKey('grp-13', keyId: 7);

        Object? error;
        try {
          await ChatRepository.distributeOrThrowForGroupSend(
            distributionService: dist,
            roomId: 'grp-13',
            currentUserId: 'me',
            memberIds: const ['bob'],
            memberDisplayNames: const {'bob': 'Bobys'},
          );
        } catch (e) {
          error = e;
        }
        expect(error, isA<GroupSenderKeyDistributionException>());
        final ex = error! as GroupSenderKeyDistributionException;
        expect(ex.blockingMemberNames, ['Bobys']);
        expect(ex.causesByMember['bob'], contains('tidak lagi aktif'));
        expect(ex.toUserMessage(), contains('Bobys'));
        expect(ex.toUserMessage(), contains('Coba lagi'));
        expect(repo.sent, isEmpty);

        memberActive = true;
        await ChatRepository.distributeOrThrowForGroupSend(
          distributionService: dist,
          roomId: 'grp-13',
          currentUserId: 'me',
          memberIds: const ['bob'],
          memberDisplayNames: const {'bob': 'Bobys'},
        );
        expect(repo.sent.length, 1);
      },
    );

    test('staleEpoch terisi dari sumber dan disebut di pesan', () async {
      final store = _StaleIntentStore();
      final repo = _MemoryChatRepo();
      final dist = _dist(store: store, repo: repo);
      await GroupE2eeService(
        store: store,
      ).generateSenderKey('grp-13b', keyId: 3);

      final report = await dist.distributeSenderKeyToGroupMembersDetailed(
        groupId: 'grp-13b',
        currentUserId: 'me',
        memberUserIds: const ['bob'],
      );
      expect(report.staleEpoch, isTrue);
      expect(report.failureCausesByMember['bob'], SkdmFailureReason.staleEpoch);

      Object? error;
      try {
        await ChatRepository.distributeOrThrowForGroupSend(
          distributionService: dist,
          roomId: 'grp-13b',
          currentUserId: 'me',
          memberIds: const ['bob'],
          memberDisplayNames: const {'bob': 'Bobys'},
        );
      } catch (e) {
        error = e;
      }
      final ex = error! as GroupSenderKeyDistributionException;
      expect(ex.staleEpoch, isTrue);
      expect(ex.toUserMessage(), contains('berubah bersamaan'));
      expect(ex.toUserMessage(), contains('Bobys'));
    });
  });

  group('C14 epoch pemenang + invalidasi identitas', () {
    test(
      'anggota sent epoch lama menerima record pemenang keyId sama',
      () async {
        final store = InMemorySenderKeyStore();
        final repo = _MemoryChatRepo();
        final dist = _dist(store: store, repo: repo);
        final e2ee = GroupE2eeService(store: store);
        final recA = await e2ee.generateSenderKey('grp-14', keyId: 5);

        var report = await dist.distributeSenderKeyToGroupMembersDetailed(
          groupId: 'grp-14',
          currentUserId: 'me',
          memberUserIds: const ['bob', 'carol'],
        );
        expect(report.allSucceeded, isTrue);
        expect(repo.sent.length, 2);
        expect((await store.getHolderLedger('grp-14', 5)).sent, {
          'bob',
          'carol',
        });

        // Epoch pemenang: keyId sama, signing key berbeda.
        final kpB = await Ed25519().newKeyPair();
        final pubB = await kpB.extractPublicKey();
        await store.saveOurSenderKey(
          SenderKeyRecord(
            groupId: 'grp-14',
            keyId: 5,
            chainKey: List<int>.filled(32, 9),
            signingKeyPair: kpB,
            signingPublicKeyBytes: pubB.bytes,
            counter: 0,
            createdAt: recA.createdAt,
            updatedAt: DateTime.now().toUtc(),
          ),
        );
        final ledger = await store.getHolderLedger('grp-14', 5);
        expect(ledger.holders, {'bob', 'carol'});
        expect(
          ledger.sent,
          isEmpty,
          reason: 'sent epoch lama bukan bukti record pemenang terpasang',
        );

        report = await dist.distributeSenderKeyToGroupMembersDetailed(
          groupId: 'grp-14',
          currentUserId: 'me',
          memberUserIds: const ['bob', 'carol'],
        );
        expect(report.allSucceeded, isTrue);
        expect(repo.sent.length, 4);
        // SKDM pemenang membawa signing pub epoch B.
        final payload = jsonDecode(repo.sent.last.content) as Map;
        final skdm = payload['payload'] as Map;
        expect(skdm['spk'], base64Encode(pubB.bytes));
        expect((await store.getHolderLedger('grp-14', 5)).sent, {
          'bob',
          'carol',
        });
      },
    );

    test('markVerified meng-await invalidasi + hook redistribusi', () async {
      final store = InMemorySenderKeyStore();
      final e2ee = GroupE2eeService(store: store);
      final rec = await e2ee.generateSenderKey('grp-14b', keyId: 2);
      await store.recordDistributionIntent('grp-14b', 2, const [
        'bob',
      ], expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes);
      await store.confirmDistributionSent('grp-14b', 2, const [
        'bob',
      ], expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes);

      final trust = E2eeKeyTrustService.forTesting(
        secureStorage: const FlutterSecureStorage(),
      )..senderKeyStoreOverrideForTest = store;
      var hookDone = false;
      trust.onRecipientIdentityChanged =
          ({required String memberId, required String currentUserId}) async {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            hookDone = true;
          };

      await trust.markVerified(
        ownerUserId: 'me',
        peerUserId: 'bob',
        currentFingerprint: 'fp-lama',
      );
      expect(hookDone, isFalse, reason: 'verifikasi pertama bukan perubahan');

      await trust.markVerified(
        ownerUserId: 'me',
        peerUserId: 'bob',
        currentFingerprint: 'fp-baru',
      );
      expect(
        hookDone,
        isTrue,
        reason: 'hook redistribusi harus selesai sebelum markVerified kembali',
      );
      expect((await store.getHolderLedger('grp-14b', 2)).sent, isEmpty);
    });

    test('invalidateAndRedistribute mengirim ulang ke grup bersama', () async {
      final store = InMemorySenderKeyStore();
      final repo = _MemoryChatRepo();
      final dist = _dist(store: store, repo: repo)
        ..sharedGroupIdsFetcherForTest =
            ({required String currentUserId, required String memberId}) async =>
                ['grp-14c'];
      await GroupE2eeService(
        store: store,
      ).generateSenderKey('grp-14c', keyId: 4);
      await dist.distributeSenderKeyToGroupMembersDetailed(
        groupId: 'grp-14c',
        currentUserId: 'me',
        memberUserIds: const ['bob'],
      );
      expect(repo.sent.length, 1);

      final report = await dist.invalidateAndRedistributeForMember(
        memberId: 'bob',
        currentUserId: 'me',
      );
      expect(report.allSucceeded, isTrue);
      expect(repo.sent.length, 2);
      expect((await store.getHolderLedger('grp-14c', 4)).sent, {'bob'});
    });
  });

  group('C15 runner pending', () {
    test('guard null/guest fail-closed, cloak melewati', () async {
      final store = InMemorySenderKeyStore();
      final repo = _MemoryChatRepo();
      final dist = _dist(store: store, repo: repo);
      final t0 = DateTime.utc(2027, 1, 2);
      await dist.registerPendingKeyRequest(
        groupId: 'grp-15',
        senderId: 'bob',
        keyId: 1,
        now: t0,
      );

      // Guard absen: tidak mengirim.
      expect(
        await dist.processDuePendingKeyRequests(
          currentUserId: 'me',
          now: t0.add(const Duration(minutes: 1)),
        ),
        0,
      );
      expect(repo.sent, isEmpty);

      // Guard sesi menolak (guest/terkunci/logout).
      dist.pendingRetrySessionGuard = (_) => false;
      dist.guestCloakGuard = (_, _) => false;
      expect(
        await dist.processDuePendingKeyRequests(
          currentUserId: 'me',
          now: t0.add(const Duration(minutes: 1)),
        ),
        0,
      );
      expect(repo.sent, isEmpty);

      // Room ter-cloak guest: dilewati.
      dist.pendingRetrySessionGuard = (_) => true;
      dist.guestCloakGuard = (_, _) => true;
      expect(
        await dist.processDuePendingKeyRequests(
          currentUserId: 'me',
          now: t0.add(const Duration(minutes: 1)),
        ),
        0,
      );
      expect(repo.sent, isEmpty);
    });

    test('registrasi ulang tidak mereset backoff/eskalasi', () async {
      final store = InMemorySenderKeyStore();
      final repo = _MemoryChatRepo();
      final dist = _dist(store: store, repo: repo);
      dist.pendingRetrySessionGuard = (_) => true;
      dist.guestCloakGuard = (_, _) => false;
      final t0 = DateTime.utc(2027, 1, 2);
      await dist.registerPendingKeyRequest(
        groupId: 'grp-15b',
        senderId: 'bob',
        keyId: 1,
        now: t0,
      );
      expect(
        await dist.processDuePendingKeyRequests(currentUserId: 'me', now: t0),
        1,
      );
      // Registrasi ulang (mis. pesan pending lain tiba) tidak mereset.
      await dist.registerPendingKeyRequest(
        groupId: 'grp-15b',
        senderId: 'bob',
        keyId: 1,
        now: t0.add(const Duration(seconds: 5)),
      );
      final dueSoon = await store.getDuePendingKeyRequests(
        now: t0.add(const Duration(seconds: 30)),
      );
      expect(
        dueSoon,
        isEmpty,
        reason: 'nextRetry backoff tidak boleh mundur ke now',
      );
      final dueLater = await store.getDuePendingKeyRequests(
        now: t0.add(const Duration(days: 1)),
      );
      expect(dueLater.single.attemptCount, 1);
      expect(dueLater.single.firstSeenAtUtc, t0);
    });

    test(
      'state terpasang bukan bukti plaintext: pending tidak dihapus',
      () async {
        final store = InMemorySenderKeyStore();
        final repo = _MemoryChatRepo();
        final dist = _dist(store: store, repo: repo);
        dist.pendingRetrySessionGuard = (_) => true;
        dist.guestCloakGuard = (_, _) => false;
        final t0 = DateTime.utc(2027, 1, 2);
        await dist.registerPendingKeyRequest(
          groupId: 'grp-15c',
          senderId: 'bob',
          keyId: 1,
          now: t0,
        );
        await store.saveSenderState(
          SenderKeyState(
            groupId: 'grp-15c',
            senderId: 'bob',
            keyId: 1,
            chainKey: List<int>.filled(32, 1),
            signingPublicKeyBytes: List<int>.filled(32, 2),
            counter: 0,
            updatedAt: t0,
          ),
        );
        expect(
          await dist.processDuePendingKeyRequests(currentUserId: 'me', now: t0),
          0,
        );
        expect(repo.sent, isEmpty, reason: 'tidak request ulang');
        final due = await store.getDuePendingKeyRequests(
          now: t0.add(const Duration(days: 1)),
        );
        expect(
          due,
          hasLength(1),
          reason: 'pending tetap hidup tanpa plaintext',
        );
        // C15 desain ulang: tanpa probe dekripsi, attempt tidak naik
        // menuju terminal (state terpasang bukan bukti).
        expect(due.single.attemptCount, 0);
        expect(due.single.lastStatus, 'stateInstalledAwaitingPlaintext');

        await dist.resolvePendingKeyRequest(
          groupId: 'grp-15c',
          senderId: 'bob',
          keyId: 1,
          plaintextProven: false,
        );
        expect(
          await store.getDuePendingKeyRequests(
            now: t0.add(const Duration(days: 1)),
          ),
          hasLength(1),
        );
        await dist.resolvePendingKeyRequest(
          groupId: 'grp-15c',
          senderId: 'bob',
          keyId: 1,
          plaintextProven: true,
        );
        expect(
          await store.getDuePendingKeyRequests(
            now: t0.add(const Duration(days: 1)),
          ),
          isEmpty,
        );
      },
    );
  });

  group('C17 unavailable sebelum cooldown + terminal durabel', () {
    test('cooldown balasan SKDM tidak menelan group_sk_unavailable', () async {
      final store = InMemorySenderKeyStore();
      final repo = _MemoryChatRepo();
      final dist = _dist(store: store, repo: repo);
      final e2ee = GroupE2eeService(store: store);
      await e2ee.generateSenderKey('grp-17', keyId: 2);

      String requestPayload(int keyId) => jsonEncode({
        'type': 'group_sk_request',
        'payload': SenderKeyRequest(
          groupId: 'grp-17',
          requesterId: 'bob',
          targetSenderId: 'me',
          keyId: keyId,
          requestedAt: DateTime.now().toUtc(),
        ).toJson(),
      });

      // Balasan SKDM keyId 2 membakar cooldown balasan.
      await dist.handleIncomingSystemControlMessageDetailed(
        senderId: 'bob',
        currentUserId: 'me',
        rawContent: requestPayload(2),
      );
      expect(repo.sent.length, 1);
      expect(jsonDecode(repo.sent.last.content)['type'], 'group_skdm');

      // Rotasi ke keyId 3; request keyId 2 dalam jendela cooldown yang sama
      // wajib tetap dibalas unavailable, bukan ditelan cooldown.
      await e2ee.generateSenderKey('grp-17', keyId: 3);
      await dist.handleIncomingSystemControlMessageDetailed(
        senderId: 'bob',
        currentUserId: 'me',
        rawContent: requestPayload(2),
      );
      final types = repo.sent
          .map((s) => jsonDecode(s.content)['type'])
          .toList();
      expect(
        types,
        contains(GroupKeyDistributionService.controlTypeSkUnavailable),
      );
    });

    test('terminal durabel tanpa pool dan gagal fetch = transient', () async {
      final repo = ChatRepository(_FakeSupabaseService('me'));
      final now = DateTime.utc(2027, 1, 2);
      final pendingMsg = Message(
        id: 'm1',
        roomId: 'grp-17b',
        senderId: 'bob',
        content: GroupE2eeService.pendingKeySentinel,
        type: MessageType.text,
        createdAt: now,
        updatedAt: now,
        isEncrypted: true,
      );
      final saved = <Message>[];
      repo.loadRoomMessagesOverrideForTest = (_) async => [pendingMsg];
      repo.fetchRawMessageContentsOverrideForTest = (ids) async => {
        'm1': GroupMessageEnvelope(
          groupId: 'grp-17b',
          senderId: 'bob',
          keyId: 4,
          counter: 0,
          nonceB64: 'bm9uY2U=',
          ciphertextB64: 'eA==',
          signatureB64: 'eQ==',
        ).toJsonString(),
      };
      repo.saveLocalMessageOverrideForTest = (msg) async => saved.add(msg);

      await repo.markGroupMessagesKeyUnavailable(
        roomId: 'grp-17b',
        senderId: 'bob',
        keyId: 4,
      );
      expect(
        saved.single.content,
        GroupE2eeService.unrecoverableCounterSentinel,
      );

      // KeyId lain tidak ditandai terminal dan tidak kembali sukses:
      // tanpa kandidat lokal cocok, penandaan belum terbukti (C17).
      saved.clear();
      await expectLater(
        repo.markGroupMessagesKeyUnavailable(
          roomId: 'grp-17b',
          senderId: 'bob',
          keyId: 99,
        ),
        throwsA(isA<PendingTerminalMarkingUnprovenException>()),
      );
      expect(saved, isEmpty);

      // Gagal fetch raw merambat (transient), bukan processed senyap.
      repo.fetchRawMessageContentsOverrideForTest = (_) async =>
          throw Exception('network');
      await expectLater(
        repo.markGroupMessagesKeyUnavailable(
          roomId: 'grp-17b',
          senderId: 'bob',
          keyId: 4,
        ),
        throwsException,
      );
    });
  });
}
