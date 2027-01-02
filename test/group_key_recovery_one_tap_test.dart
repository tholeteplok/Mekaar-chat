import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/group_sender_key_models.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/chat/services/group_key_recovery_coordinator.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeChatRepoForSkRequest extends ChatRepository {
  _FakeChatRepoForSkRequest() : super(SupabaseService());

  final List<String> sentControlPayloads = [];

  @override
  Future<String> createRoom(
    String otherUserId,
    String type, {
    bool screenshotProtectionEnabled = true,
  }) async =>
      'direct_$otherUserId';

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
    sentControlPayloads.add(content);
    final now = DateTime.utc(2026, 12, 28, 21, 0, 0);
    return Message(
      id: 'ctrl_${sentControlPayloads.length}',
      roomId: roomId,
      senderId: 'salma',
      content: content,
      type: type,
      createdAt: now,
      updatedAt: now,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const groupId = 'group-recovery-test';
  const aliceId = 'alice';
  const salmaId = 'salma';
  final aliceX25519B64 = base64Encode(List<int>.filled(32, 7));

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  Future<({
    GroupE2eeService aliceOldE2ee,
    GroupE2eeService aliceNewE2ee,
    GroupE2eeService salmaE2ee,
    InMemorySenderKeyStore salmaStore,
    E2eeKeyTrustService trustService,
    SimpleKeyPair aliceOldIdKey,
    SimpleKeyPair aliceNewIdKey,
    String aliceOldIdPubB64,
    String aliceNewIdPubB64,
    String aliceOldEdFp,
    String aliceNewEdFp,
    String aliceXFp,
  })> buildActors() async {
    final aliceOldStore = InMemorySenderKeyStore();
    final aliceNewStore = InMemorySenderKeyStore();
    final salmaStore = InMemorySenderKeyStore();
    final ed = Ed25519();
    final aliceOldIdKey = await ed.newKeyPair();
    final aliceNewIdKey = await ed.newKeyPair();
    final aliceOldIdPubB64 =
        base64Encode((await aliceOldIdKey.extractPublicKey()).bytes);
    final aliceNewIdPubB64 =
        base64Encode((await aliceNewIdKey.extractPublicKey()).bytes);
    final trustService = E2eeKeyTrustService.forTesting();

    return (
      aliceOldE2ee: GroupE2eeService(
        store: aliceOldStore,
        initialIdentityKeyPair: aliceOldIdKey,
      ),
      aliceNewE2ee: GroupE2eeService(
        store: aliceNewStore,
        initialIdentityKeyPair: aliceNewIdKey,
      ),
      salmaE2ee: GroupE2eeService(store: salmaStore),
      salmaStore: salmaStore,
      trustService: trustService,
      aliceOldIdKey: aliceOldIdKey,
      aliceNewIdKey: aliceNewIdKey,
      aliceOldIdPubB64: aliceOldIdPubB64,
      aliceNewIdPubB64: aliceNewIdPubB64,
      aliceOldEdFp: E2eeService.getPublicKeyFingerprint(aliceOldIdPubB64),
      aliceNewEdFp: E2eeService.getPublicKeyFingerprint(aliceNewIdPubB64),
      aliceXFp: E2eeService.getPublicKeyFingerprint(aliceX25519B64),
    );
  }

  group('Brief: Verifikasi satu ketuk pemulihan pesan grup baru', () {
    test(
      'instal ulang Alice keyId 1 konflik SKDM terkarantina bukan processed',
      () async {
        final a = await buildActors();
        final now = DateTime.now().toUtc();

        // Pasang sender state lama Alice keyId 1 di sisi Salma.
        final oldRec = await a.aliceOldE2ee.generateSenderKey(groupId, keyId: 1);
        final oldReg = await a.salmaE2ee.registerSenderKeyState(
          groupId: groupId,
          senderId: aliceId,
          keyId: oldRec.keyId,
          chainKey: oldRec.chainKey,
          signingPublicKeyBytes: oldRec.signingPublicKeyBytes,
          counter: 0,
        );
        expect(oldReg, SenderKeyRegistrationResult.installed);
        await a.trustService.evaluatePeerFingerprint(
          ownerUserId: salmaId,
          peerUserId: aliceId,
          currentFingerprint: a.aliceXFp,
          currentEd25519Fingerprint: a.aliceOldEdFp,
          namespace: KeyTrustNamespace.v1,
        );

        // Alice instal ulang dengan keyId 1 & kunci tanda tangan baru.
        final newRec = await a.aliceNewE2ee.generateSenderKey(groupId, keyId: 1);
        final dist = GroupKeyDistributionService(
          groupE2eeService: a.aliceNewE2ee,
          senderKeyStore: a.salmaStore,
          keyTrustService: a.trustService,
          identityKeyResolver: (_) async => a.aliceNewIdPubB64,
          membershipVerifier: (_, _, _) async => true,
        );
        final skdmNew = await dist.buildSignedSkdm(
          newRec,
          aliceId,
          identityKeyPair: a.aliceNewIdKey,
        );

        final salmaDist = GroupKeyDistributionService(
          groupE2eeService: a.salmaE2ee,
          senderKeyStore: a.salmaStore,
          keyTrustService: a.trustService,
          identityKeyResolver: (_) async => a.aliceNewIdPubB64,
          membershipVerifier: (_, _, _) async => true,
        );

        final res = await salmaDist.verifyAndProcessSkdmDetailed(
          skdmNew,
          expectedSenderId: aliceId,
          currentUserId: salmaId,
          now: now,
        );
        expect(res.outcome, SystemControlProcessOutcome.quarantinedConflict);
        expect(res.reason, SkdmFailureReason.signingKeyConflictQuarantined);

        // Kandidat tersimpan persisten & state lama belum ditimpa.
        final quarantined = await a.salmaStore.getQuarantinedCandidates(
          groupId: groupId,
          senderId: aliceId,
          keyId: 1,
          now: now,
        );
        expect(quarantined, hasLength(1));
        expect(quarantined.first.identityEd25519Fingerprint, a.aliceNewEdFp);

        final activeState =
            await a.salmaStore.getSenderState(groupId, aliceId, 1);
        expect(activeState!.signingPublicKeyBytes, oldRec.signingPublicKeyBytes);
      },
    );

    test(
      'satu ketuk verifikasi menerapkan kandidat dan pesan baru berikutnya terbaca',
      () async {
        final a = await buildActors();
        final now = DateTime.now().toUtc();
        final oldRec = await a.aliceOldE2ee.generateSenderKey(groupId, keyId: 1);
        await a.salmaE2ee.registerSenderKeyState(
          groupId: groupId,
          senderId: aliceId,
          keyId: 1,
          chainKey: oldRec.chainKey,
          signingPublicKeyBytes: oldRec.signingPublicKeyBytes,
        );

        final newRec = await a.aliceNewE2ee.generateSenderKey(groupId, keyId: 1);
        final salmaDist = GroupKeyDistributionService(
          groupE2eeService: a.salmaE2ee,
          senderKeyStore: a.salmaStore,
          keyTrustService: a.trustService,
          identityKeyResolver: (_) async => a.aliceNewIdPubB64,
          membershipVerifier: (_, _, _) async => true,
        );
        final skdmNew = await salmaDist.buildSignedSkdm(
          newRec,
          aliceId,
          identityKeyPair: a.aliceNewIdKey,
        );
        final quarantineRes = await salmaDist.verifyAndProcessSkdmDetailed(
          skdmNew,
          expectedSenderId: aliceId,
          currentUserId: salmaId,
          now: now,
        );
        expect(
          quarantineRes.outcome,
          SystemControlProcessOutcome.quarantinedConflict,
        );

        final msgNew = await a.aliceNewE2ee.encryptGroupMessage(
          groupId: groupId,
          senderId: aliceId,
          plaintext: 'Halo sesudah instal ulang!',
        );

        // Sebelum verifikasi, pesan baru masih gagal tanda tangan.
        await expectLater(
          a.salmaE2ee.decryptGroupMessage(
            groupId: groupId,
            senderId: aliceId,
            envelope: msgNew,
          ),
          throwsA(isA<GroupE2eeSignatureException>()),
        );

        final chatRepo = _FakeChatRepoForSkRequest();
        final coord = GroupKeyRecoveryCoordinator(
          keyTrustService: a.trustService,
          groupE2eeService: a.salmaE2ee,
          senderKeyStore: a.salmaStore,
          distributionService: salmaDist,
          peerKeyFetcher: (_) async => (
            x25519PublicKey: aliceX25519B64,
            ed25519IdentityKey: a.aliceNewIdPubB64,
          ),
          activeMemberChecker: (_, _, _) async => true,
          targetedRetryRunner: ({required roomId, required senderId, keyId}) async =>
              (
                recoveredCount: 0,
                unrecoverableCounterCount: 0,
                remainingFailedCount: 0,
                fetchFailed: false,
              ),
          isDecoyChecker: () => false,
        );

        final recRes = await coord.verifyAndRecoverGroupMember(
          groupId: groupId,
          ownerUserId: salmaId,
          memberUserId: aliceId,
          displayedX25519Fingerprint: a.aliceXFp,
          displayedEd25519Fingerprint: a.aliceNewEdFp,
          chatRepository: chatRepo,
        );
        expect(recRes.status, GroupKeyRecoveryStatus.appliedAndRecovered);
        expect(recRes.appliedKeyIds, [1]);

        final decrypted = await a.salmaE2ee.decryptGroupMessage(
          groupId: groupId,
          senderId: aliceId,
          envelope: msgNew,
        );
        expect(decrypted, 'Halo sesudah instal ulang!');
      },
    );

    test(
      'verifikasi selesai sebelum perbaikan sembuh lewat SK request tanpa verifikasi ulang',
      () async {
        final a = await buildActors();
        final now = DateTime.now().toUtc();
        final oldRec = await a.aliceOldE2ee.generateSenderKey(groupId, keyId: 1);
        await a.salmaE2ee.registerSenderKeyState(
          groupId: groupId,
          senderId: aliceId,
          keyId: 1,
          chainKey: oldRec.chainKey,
          signingPublicKeyBytes: oldRec.signingPublicKeyBytes,
        );

        // Salma sudah memverifikasi sidik jari baru Alice sebelum perbaikan.
        await a.trustService.markVerified(
          ownerUserId: salmaId,
          peerUserId: aliceId,
          currentFingerprint: a.aliceXFp,
          currentEd25519Fingerprint: a.aliceNewEdFp,
          namespace: KeyTrustNamespace.v1,
        );

        final newRec = await a.aliceNewE2ee.generateSenderKey(groupId, keyId: 1);
        final salmaDist = GroupKeyDistributionService(
          groupE2eeService: a.salmaE2ee,
          senderKeyStore: a.salmaStore,
          keyTrustService: a.trustService,
          identityKeyResolver: (_) async => a.aliceNewIdPubB64,
          membershipVerifier: (_, _, _) async => true,
        );
        final skdmReply = await salmaDist.buildSignedSkdm(
          newRec,
          aliceId,
          identityKeyPair: a.aliceNewIdKey,
        );

        final res = await salmaDist.verifyAndProcessSkdmDetailed(
          skdmReply,
          expectedSenderId: aliceId,
          currentUserId: salmaId,
          now: now,
        );
        expect(res.outcome, SystemControlProcessOutcome.processed);

        final msg = await a.aliceNewE2ee.encryptGroupMessage(
          groupId: groupId,
          senderId: aliceId,
          plaintext: 'Sembuh otomatis',
        );
        expect(
          await a.salmaE2ee.decryptGroupMessage(
            groupId: groupId,
            senderId: aliceId,
            envelope: msg,
          ),
          'Sembuh otomatis',
        );
      },
    );

    test(
      'pesan baru 20.46/20.49 counter terjangkau berubah di tempat sesudah pemulihan',
      () async {
        final a = await buildActors();
        final newRec = await a.aliceNewE2ee.generateSenderKey(groupId, keyId: 1);
        final env2046 = await a.aliceNewE2ee.encryptGroupMessage(
          groupId: groupId,
          senderId: aliceId,
          plaintext: 'Pesan 20.46',
        );
        final env2049 = await a.aliceNewE2ee.encryptGroupMessage(
          groupId: groupId,
          senderId: aliceId,
          plaintext: 'Pesan 20.49',
        );

        await a.salmaE2ee.registerSenderKeyState(
          groupId: groupId,
          senderId: aliceId,
          keyId: 1,
          chainKey: newRec.chainKey,
          signingPublicKeyBytes: newRec.signingPublicKeyBytes,
          counter: 0,
        );

        final chatRepo = _FakeChatRepoForSkRequest();
        chatRepo.groupE2eeServiceOverrideForTest = a.salmaE2ee;
        chatRepo.loadLocalMessageOverrideForTest = (_) async => null;
        chatRepo.saveLocalMessageOverrideForTest = (_) async {};

        final msg1 = Message(
          id: 'm2046',
          roomId: groupId,
          senderId: aliceId,
          content: GroupE2eeService.undecryptableSentinel,
          type: MessageType.text,
          isEncrypted: true,
          createdAt: DateTime.utc(2026, 12, 28, 13, 46, 0),
          updatedAt: DateTime.utc(2026, 12, 28, 13, 46, 0),
        );
        final msg2 = Message(
          id: 'm2049',
          roomId: groupId,
          senderId: aliceId,
          content: GroupE2eeService.undecryptableSentinel,
          type: MessageType.text,
          isEncrypted: true,
          createdAt: DateTime.utc(2026, 12, 28, 13, 49, 0),
          updatedAt: DateTime.utc(2026, 12, 28, 13, 49, 0),
        );
        final pool = <String, Message>{'m2046': msg1, 'm2049': msg2};
        final ctrl = StreamController<List<Message>>.broadcast();
        final emitted = <List<Message>>[];
        final sub = ctrl.stream.listen(emitted.add);
        chatRepo.registerActiveRoomPoolForTest(groupId, pool, controller: ctrl);

        final retryRes = await chatRepo.retryTargetedGroupMessages(
          roomId: groupId,
          senderId: aliceId,
          keyId: 1,
          rawEnvelopeFetcherForTest: (_) async => {
            'm2046': env2046.toJsonString(),
            'm2049': env2049.toJsonString(),
          },
        );
        await Future<void>.delayed(Duration.zero);

        expect(retryRes.recoveredCount, 2);
        expect(retryRes.unrecoverableCounterCount, 0);
        expect(pool['m2046']!.content, 'Pesan 20.46');
        expect(pool['m2049']!.content, 'Pesan 20.49');
        expect(emitted, isNotEmpty);

        await sub.cancel();
        await ctrl.close();
      },
    );

    test(
      'counter kandidat terlewati jujur perlu kirim ulang, pesan sesudahnya terbaca',
      () async {
        final a = await buildActors();
        await a.aliceNewE2ee.generateSenderKey(groupId, keyId: 1);
        final env0 = await a.aliceNewE2ee.encryptGroupMessage(
          groupId: groupId,
          senderId: aliceId,
          plaintext: 'Terlewati',
        );
        final recAfter0 =
            await a.aliceNewE2ee.getOrGenerateOurSenderKey(groupId);
        final env1 = await a.aliceNewE2ee.encryptGroupMessage(
          groupId: groupId,
          senderId: aliceId,
          plaintext: 'Terbaca',
        );

        await a.salmaE2ee.registerSenderKeyState(
          groupId: groupId,
          senderId: aliceId,
          keyId: 1,
          chainKey: recAfter0.chainKey,
          signingPublicKeyBytes: recAfter0.signingPublicKeyBytes,
          counter: 1,
        );

        final chatRepo = _FakeChatRepoForSkRequest();
        chatRepo.groupE2eeServiceOverrideForTest = a.salmaE2ee;
        chatRepo.loadLocalMessageOverrideForTest = (_) async => null;
        chatRepo.saveLocalMessageOverrideForTest = (_) async {};

        final pool = <String, Message>{
          'm0': Message(
            id: 'm0',
            roomId: groupId,
            senderId: aliceId,
            content: GroupE2eeService.undecryptableSentinel,
            type: MessageType.text,
            isEncrypted: true,
            createdAt: DateTime.utc(2026, 12, 28, 13, 46, 0),
            updatedAt: DateTime.utc(2026, 12, 28, 13, 46, 0),
          ),
          'm1': Message(
            id: 'm1',
            roomId: groupId,
            senderId: aliceId,
            content: GroupE2eeService.undecryptableSentinel,
            type: MessageType.text,
            isEncrypted: true,
            createdAt: DateTime.utc(2026, 12, 28, 13, 47, 0),
            updatedAt: DateTime.utc(2026, 12, 28, 13, 47, 0),
          ),
        };
        chatRepo.registerActiveRoomPoolForTest(groupId, pool);

        final retryRes = await chatRepo.retryTargetedGroupMessages(
          roomId: groupId,
          senderId: aliceId,
          keyId: 1,
          rawEnvelopeFetcherForTest: (_) async => {
            'm0': env0.toJsonString(),
            'm1': env1.toJsonString(),
          },
        );
        expect(retryRes.recoveredCount, 1);
        expect(retryRes.unrecoverableCounterCount, 1);
        expect(
          pool['m0']!.content,
          GroupE2eeService.unrecoverableCounterSentinel,
        );
        expect(pool['m1']!.content, 'Terbaca');
      },
    );

    test('keyId awal acak positif dan rotasi overflow aman', () async {
      final s1 = InMemorySenderKeyStore();
      final s2 = InMemorySenderKeyStore();
      final e1 = GroupE2eeService(store: s1);
      final e2 = GroupE2eeService(store: s2);
      final r1 = await e1.getOrGenerateOurSenderKey(groupId);
      final r2 = await e2.getOrGenerateOurSenderKey(groupId);
      expect(r1.keyId, greaterThan(0));
      expect(r2.keyId, greaterThan(0));
      expect(r1.keyId, isNot(equals(r2.keyId)));

      // Record existing tidak berubah.
      expect((await e1.getOrGenerateOurSenderKey(groupId)).keyId, r1.keyId);

      // Rotasi normal +1 dan near-overflow acak != existing.
      expect(GroupE2eeService.nextRotationKeyId(42), 43);
      final nearMax = GroupE2eeService.nextRotationKeyId(
        GroupE2eeService.maxSafeKeyId - 1,
        random: Random(7),
      );
      expect(nearMax, greaterThan(0));
      expect(nearMax, isNot(equals(GroupE2eeService.maxSafeKeyId - 1)));
    });

    test('retensi berbasis updated_at menyimpan keyId acak besar & membuang state lama', () async {
      final store = InMemorySenderKeyStore();
      final base = DateTime.utc(2026, 12, 28, 10, 0, 0);
      for (final item in [
        (kid: 500000, min: 1),
        (kid: 100, min: 2),
        (kid: 900000, min: 3),
        (kid: 7, min: 4),
      ]) {
        await store.saveSenderState(
          SenderKeyState(
            groupId: groupId,
            senderId: aliceId,
            keyId: item.kid,
            chainKey: List<int>.filled(32, item.min),
            signingPublicKeyBytes: List<int>.filled(32, item.min),
            counter: 0,
            updatedAt: base.add(Duration(minutes: item.min)),
          ),
        );
        await store.saveSkippedKey(
          SkippedMessageKey(
            groupId: groupId,
            senderId: aliceId,
            keyId: item.kid,
            counter: 0,
            messageKey: List<int>.filled(32, item.min),
            expiresAt: base.add(const Duration(days: 30)),
          ),
        );
      }

      await store.pruneSenderStatesByRecency(
        groupId,
        aliceId,
        maxStates: 3,
        keepKeyId: 7,
      );
      expect(await store.getSenderState(groupId, aliceId, 500000), isNull);
      expect(await store.getSkippedKeyCount(groupId, aliceId, 500000), 0);
      expect(await store.getSenderState(groupId, aliceId, 100), isNotNull);
      expect(await store.getSenderState(groupId, aliceId, 900000), isNotNull);
      expect(await store.getSenderState(groupId, aliceId, 7), isNotNull);
    });

    test('requestSenderKeyOnSignatureFailure menghormati cooldown 5 menit & guest cloak', () async {
      final repo = _FakeChatRepoForSkRequest();
      final dist = GroupKeyDistributionService(
        chatRepository: repo,
        senderKeyStore: InMemorySenderKeyStore(),
        membershipVerifier: (_, _, _) async => true,
      )..guestCloakGuard = ((_, _) => false);
      final t0 = DateTime.utc(2026, 12, 28, 12, 0, 0);

      final calls = await Future.wait([
        dist.requestSenderKeyOnSignatureFailure(
          groupId: groupId,
          currentUserId: salmaId,
          targetSenderId: aliceId,
          keyId: 1,
          now: t0,
        ),
        dist.requestSenderKeyOnSignatureFailure(
          groupId: groupId,
          currentUserId: salmaId,
          targetSenderId: aliceId,
          keyId: 1,
          now: t0,
        ),
      ]);
      expect(repo.sentControlPayloads, hasLength(1));
      expect(calls.where((v) => v).isNotEmpty, isTrue);

      // Dalam 5 menit diblokir.
      final withinCooldown = await dist.requestSenderKeyOnSignatureFailure(
        groupId: groupId,
        currentUserId: salmaId,
        targetSenderId: aliceId,
        keyId: 1,
        now: t0.add(const Duration(minutes: 4)),
      );
      expect(withinCooldown, isFalse);
      expect(repo.sentControlPayloads, hasLength(1));

      // Guest cloak memblokir.
      dist.guestCloakGuard = (_, _) => true;
      final afterCooldownCloaked = await dist.requestSenderKeyOnSignatureFailure(
        groupId: groupId,
        currentUserId: salmaId,
        targetSenderId: aliceId,
        keyId: 1,
        now: t0.add(const Duration(minutes: 6)),
      );
      expect(afterCooldownCloaked, isFalse);
    });

    test('struktural: tidak ada keyId - 2 atau purgeOldSenderStates di lib/', () {
      final e2ee =
          File('lib/data/services/group_e2ee_service.dart').readAsStringSync();
      final store = File('lib/data/services/group_sender_key_store.dart')
          .readAsStringSync();
      final localDb = File('lib/data/services/local_message_database.dart')
          .readAsStringSync();
      final chatScreen =
          File('lib/features/chat/screens/chat_screen.dart').readAsStringSync();
      final groupDetails =
          File('lib/features/chat/screens/group_details_screen.dart')
              .readAsStringSync();
      final contactSettings =
          File('lib/features/chat/screens/contact_settings_screen.dart')
              .readAsStringSync();

      expect(e2ee, isNot(contains('keyId - 2')));
      expect(e2ee, isNot(contains('purgeOldSenderStates')));
      expect(store, contains('tableSkdmQuarantine'));
      expect(store, contains('_ensureQuarantineTable'));
      expect(localDb, contains('_groupSkdmQuarantineTableName'));
      expect(chatScreen, contains('GroupKeyRecoverySheet.show'));
      expect(groupDetails, contains('GroupKeyRecoverySheet.show'));
      expect(contactSettings, contains('GroupKeyRecoveryCoordinator'));
      expect(chatScreen, isNot(contains('memeriksa di detail grup')));
    });
  });
}
