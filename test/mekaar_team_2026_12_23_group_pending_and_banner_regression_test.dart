import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mekaar_chat/core/utils/e2ee_sentinel_presenter.dart';
import 'package:mekaar_chat/data/models/group_skdm_models.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeDirectChatRepository implements ChatRepository {
  final List<({String roomId, String content, MessageType type, bool isGroup})>
      sentMessages = [];

  @override
  Future<String> createRoom(
    String otherUserId,
    String type, {
    bool screenshotProtectionEnabled = true,
  }) async {
    return 'direct_$otherUserId';
  }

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
    sentMessages.add((
      roomId: roomId,
      content: content,
      type: type,
      isGroup: isGroup,
    ));
    final now = DateTime.parse('2026-12-23T15:08:00Z');
    return Message(
      id: 'msg_${sentMessages.length}',
      roomId: roomId,
      senderId: 'alice',
      content: content,
      type: type,
      createdAt: now,
      updatedAt: now,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSupabaseService extends SupabaseService {
  final SupabaseClient _fakeClient;

  _FakeSupabaseService(this._fakeClient);

  @override
  SupabaseClient get client => _fakeClient;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('mekaar_team_2026_12_23 regression suite', () {
    test(
      'mekaar_team_2026_12_23_alice_2158_stale_and_2207_fresh_recover_after_skdm',
      () async {
        final aliceStore = InMemorySenderKeyStore();
        final aliceE2ee = GroupE2eeService(store: aliceStore);
        final bobStore = InMemorySenderKeyStore();
        final bobE2ee = GroupE2eeService(store: bobStore);
        final aliceIdKey = await aliceE2ee.getOrGenerateIdentityKeyPair(
          userId: 'alice',
        );
        final aliceIdPubB64 = base64Encode(
          (await aliceIdKey.extractPublicKey()).bytes,
        );

        const groupId = 'group-mekaar-team';
        final aliceDist = GroupKeyDistributionService(
          senderKeyStore: aliceStore,
          groupE2eeService: aliceE2ee,
          identityKeyResolver: (id) async =>
              id == 'alice' ? aliceIdPubB64 : null,
        );
        final bobDist = GroupKeyDistributionService(
          senderKeyStore: bobStore,
          groupE2eeService: bobE2ee,
          identityKeyResolver: (id) async =>
              id == 'alice' ? aliceIdPubB64 : null,
          membershipVerifier: (_, _, _) async => true,
        );

        // Alice generates sender key at counter 0 and signs SKDM BEFORE encrypting
        final aliceRecord = await aliceE2ee.generateSenderKey(
          groupId,
          keyId: 1,
        );
        final skdm = await aliceDist.buildSignedSkdm(
          aliceRecord,
          'alice',
          identityKeyPair: aliceIdKey,
        );

        // Alice sends 21:58 WIB (14:58 UTC) "Heh" and 22:07 WIB (15:07 UTC) "Aneh"
        final env2158 = await aliceE2ee.encryptGroupMessage(
          groupId: groupId,
          senderId: 'alice',
          plaintext: 'Heh',
        );
        final env2207 = await aliceE2ee.encryptGroupMessage(
          groupId: groupId,
          senderId: 'alice',
          plaintext: 'Aneh',
        );
        final t2158 = DateTime.parse('2026-12-23T14:58:00Z');
        final t2207 = DateTime.parse('2026-12-23T15:07:00Z');
        final screenTime = DateTime.parse('2026-12-23T15:07:30Z');

        // Receiver has NO sender state -> both fail with MissingSenderState -> pendingKeySentinel
        await expectLater(
          bobE2ee.decryptGroupMessage(
            groupId: groupId,
            senderId: 'alice',
            envelope: env2158,
          ),
          throwsA(isA<GroupE2eeMissingSenderStateException>()),
        );
        await expectLater(
          bobE2ee.decryptGroupMessage(
            groupId: groupId,
            senderId: 'alice',
            envelope: env2207,
          ),
          throwsA(isA<GroupE2eeMissingSenderStateException>()),
        );

        // At 22:07:30 WIB, presenter shows 21:58 as pendingStale (>5m) and 22:07 as pendingFresh (<5m)
        expect(
          E2eeSentinelPresenter.classify(
            GroupE2eeService.pendingKeySentinel,
            createdAt: t2158,
            now: screenTime,
          ),
          E2eeSentinelKind.pendingStale,
        );
        expect(
          E2eeSentinelPresenter.humanTextFor(
            GroupE2eeService.pendingKeySentinel,
            createdAt: t2158,
            now: screenTime,
          ),
          E2eeSentinelPresenter.staleOrUnrecoverableText,
        );
        expect(
          E2eeSentinelPresenter.classify(
            GroupE2eeService.pendingKeySentinel,
            createdAt: t2207,
            now: screenTime,
          ),
          E2eeSentinelKind.pendingFresh,
        );
        expect(
          E2eeSentinelPresenter.humanTextFor(
            GroupE2eeService.pendingKeySentinel,
            createdAt: t2207,
            now: screenTime,
          ),
          E2eeSentinelPresenter.pendingKeyFreshText,
        );

        // Once valid SKDM is processed, BOTH 21:58 and 22:07 recover cleanly
        final result = await bobDist.verifyAndProcessSkdmDetailed(
          skdm,
          expectedSenderId: 'alice',
          currentUserId: 'bob',
        );
        expect(result.outcome, SystemControlProcessOutcome.processed);
        expect(result.reason, SkdmFailureReason.none);

        expect(
          await bobE2ee.decryptGroupMessage(
            groupId: groupId,
            senderId: 'alice',
            envelope: env2158,
          ),
          'Heh',
        );
        expect(
          await bobE2ee.decryptGroupMessage(
            groupId: groupId,
            senderId: 'alice',
            envelope: env2207,
          ),
          'Aneh',
        );
      },
    );

    test(
      'zero_row_profile_update_returns_identityPublished_false_and_skips_distributed_marker',
      () async {
        final mockHttp = MockClient((request) async {
          if (request.url.path.endsWith('/public_profiles')) {
            return http.Response(
              'null',
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          if (request.url.path.endsWith('/profiles') &&
              request.method == 'PATCH') {
            // Simulate PostgREST 0 rows affected (RLS / missing row) returning null for maybeSingle()
            return http.Response(
              '[]',
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response(
            '[]',
            200,
            headers: {'content-type': 'application/json'},
          );
        });
        final fakeClient = SupabaseClient(
          'https://example.supabase.co',
          'anon-test-key',
          httpClient: mockHttp,
        );

        final store = InMemorySenderKeyStore();
        final e2ee = GroupE2eeService(store: store);
        final repo = _FakeDirectChatRepository();
        final dist = GroupKeyDistributionService(
          senderKeyStore: store,
          groupE2eeService: e2ee,
          chatRepository: repo,
          supabaseService: _FakeSupabaseService(fakeClient),
        );

        const groupId = 'group-mekaar-team';
        final record = await e2ee.generateSenderKey(groupId, keyId: 1);

        await dist.distributeSenderKeyToGroupMembers(
          groupId: groupId,
          currentUserId: 'alice',
          memberUserIds: const ['bob'],
        );

        // D1/M1: identitas belum terbit -> 0 SKDM dikirim & ledger kosong.
        expect(repo.sentMessages, isEmpty);
        final ledger = await store.getHolderLedger(
          groupId,
          record.keyId,
        );
        expect(ledger.holders, isNot(contains('bob')));
      },
    );

    test(
      'clone_overwrite_causes_signatureInvalidFreshKey_then_sk_request_forces_server_check_and_recovers',
      () async {
        final ed = Ed25519();
        final cloneKeyPair = await ed.newKeyPair();
        final clonePubB64 = base64Encode(
          (await cloneKeyPair.extractPublicKey()).bytes,
        );

        String? serverEd25519Key;
        var patchCount = 0;

        final mockHttp = MockClient((request) async {
          if (request.url.path.endsWith('/public_profiles')) {
            if (serverEd25519Key == null) {
              return http.Response(
                '[]',
                200,
                headers: {'content-type': 'application/json'},
                request: request,
              );
            }
            return http.Response(
              jsonEncode([
                {'ed25519_identity_key': serverEd25519Key},
              ]),
              200,
              headers: {'content-type': 'application/json'},
              request: request,
            );
          }
          if (request.url.path.endsWith('/profiles') &&
              request.method == 'PATCH') {
            patchCount++;
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            serverEd25519Key = body['ed25519_identity_key'] as String?;
            final acceptHeader = request.headers.entries
                .firstWhere(
                  (e) => e.key.toLowerCase() == 'accept',
                  orElse: () => const MapEntry('', ''),
                )
                .value;
            final isSingle =
                acceptHeader.contains('application/vnd.pgrst.object+json');
            final payload = isSingle
                ? {'ed25519_identity_key': serverEd25519Key}
                : [
                    {'ed25519_identity_key': serverEd25519Key},
                  ];
            return http.Response(
              jsonEncode(payload),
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
        );
        final aliceStore = InMemorySenderKeyStore();
        final aliceE2ee = GroupE2eeService(store: aliceStore);
        final aliceRepo = _FakeDirectChatRepository();
        final aliceDist = GroupKeyDistributionService(
          senderKeyStore: aliceStore,
          groupE2eeService: aliceE2ee,
          chatRepository: aliceRepo,
          supabaseService: _FakeSupabaseService(fakeClient),
          membershipVerifier: (_, _, _) async => true,
        );

        final bobStore = InMemorySenderKeyStore();
        final bobE2ee = GroupE2eeService(store: bobStore);
        final bobDist = GroupKeyDistributionService(
          senderKeyStore: bobStore,
          groupE2eeService: bobE2ee,
          identityKeyResolver: (id) async =>
              id == 'alice' ? serverEd25519Key : null,
          membershipVerifier: (_, _, _) async => true,
        );

        const groupId = 'group-mekaar-team';
        await aliceE2ee.generateSenderKey(groupId, keyId: 1);

        // 1. Alice initially publishes her key A -> cached in RAM
        await aliceDist.distributeSenderKeyToGroupMembers(
          groupId: groupId,
          currentUserId: 'alice',
          memberUserIds: const ['bob'],
        );
        expect(patchCount, 1);
        final firstSkdmPayload =
            jsonDecode(aliceRepo.sentMessages.last.content)
                as Map<String, dynamic>;
        final firstSkdm = SenderKeyDistributionMessage.tryParse(
          firstSkdmPayload['payload'],
        )!;

        // 2. Clone overwrites Alice's server profile with key B
        serverEd25519Key = clonePubB64;

        // 3. Bob rejects first SKDM signed by key A because server now holds key B
        final rejectRes = await bobDist.verifyAndProcessSkdmDetailed(
          firstSkdm,
          expectedSenderId: 'alice',
          currentUserId: 'bob',
        );
        expect(rejectRes.outcome, SystemControlProcessOutcome.permanentReject);
        expect(rejectRes.reason, SkdmFailureReason.signatureInvalidFreshKey);

        // 4. Bob sends group_sk_request -> Alice handles with forceServerCheck: true,
        //    detects mismatch despite fresh RAM cache, re-publishes key A, and replies
        final reqJson = jsonEncode({
          'type': GroupKeyDistributionService.controlTypeSkRequest,
          'payload': SenderKeyRequest(
            groupId: groupId,
            requesterId: 'bob',
            targetSenderId: 'alice',
            keyId: 1,
            requestedAt: DateTime.now().toUtc(),
          ).toJson(),
        });
        final handleRes = await aliceDist
            .handleIncomingSystemControlMessageDetailed(
          senderId: 'bob',
          currentUserId: 'alice',
          rawContent: reqJson,
        );
        expect(handleRes.outcome, SystemControlProcessOutcome.processed);
        expect(patchCount, 2);

        // 5. Bob verifies Alice's reply SKDM and succeeds
        final replyPayload =
            jsonDecode(aliceRepo.sentMessages.last.content)
                as Map<String, dynamic>;
        final replySkdm = SenderKeyDistributionMessage.tryParse(
          replyPayload['payload'],
        )!;
        final acceptRes = await bobDist.verifyAndProcessSkdmDetailed(
          replySkdm,
          expectedSenderId: 'alice',
          currentUserId: 'bob',
        );
        expect(acceptRes.outcome, SystemControlProcessOutcome.processed);
        expect(acceptRes.reason, SkdmFailureReason.none);
      },
    );

    test(
      'sk_request_reply_does_not_arm_cooldown_when_identityPublished_is_false',
      () async {
        final store = InMemorySenderKeyStore();
        final e2ee = GroupE2eeService(store: store);
        final repo = _FakeDirectChatRepository();
        final dist = GroupKeyDistributionService(
          senderKeyStore: store,
          groupE2eeService: e2ee,
          chatRepository: repo,
          membershipVerifier: (_, _, _) async => true,
        );

        const groupId = 'group-mekaar-team';
        await e2ee.generateSenderKey(groupId, keyId: 1);

        final reqJson = jsonEncode({
          'type': GroupKeyDistributionService.controlTypeSkRequest,
          'payload': SenderKeyRequest(
            groupId: groupId,
            requesterId: 'bob',
            targetSenderId: 'alice',
            keyId: 1,
            requestedAt: DateTime.now().toUtc(),
          ).toJson(),
        });

        // First reply fails identityPublished -> cooldown MUST NOT be armed
        dist.identityKeyPublisherOverrideForTest = (_, _) async => false;
        await dist.handleIncomingSystemControlMessageDetailed(
          senderId: 'bob',
          currentUserId: 'alice',
          rawContent: reqJson,
        );
        // D1/M1: identitas belum terbit -> 0 SKDM dikirim & ledger kosong.
        expect(repo.sentMessages, isEmpty);
        expect((await store.getHolderLedger(groupId, 1)).holders, isEmpty);

        // Immediate second request retries without waiting 15s and succeeds
        dist.identityKeyPublisherOverrideForTest = (_, _) async => true;
        await dist.handleIncomingSystemControlMessageDetailed(
          senderId: 'bob',
          currentUserId: 'alice',
          rawContent: reqJson,
        );
        expect(repo.sentMessages, hasLength(1));
        expect(
          (await store.getHolderLedger(groupId, 1)).sent,
          contains('bob'),
        );
      },
    );

    test(
      'interleaving_E2eeRoomStatusNotifier_group_never_drops_to_peerMissingKey',
      () async {
        final prevStatus = E2eeService.instance.identityStatusNotifier.value;
        E2eeService.instance.identityStatusNotifier.value =
            const OwnIdentityFingerprintStatus(
              status: OwnIdentitySyncStatus.synced,
            );
        addTearDown(() {
          E2eeService.instance.identityStatusNotifier.value = prevStatus;
        });

        final notifier = E2eeRoomStatusNotifier('group-mekaar-team');
        addTearDown(notifier.dispose);

        await Future<void>.delayed(const Duration(milliseconds: 50));
        notifier.configureForRoom(isGroup: true, encryptionVersion: 1);
        expect(notifier.state, E2eeRoomStatus.groupE2eeReady);

        // Wait past both 350ms delays in the constructor's cancelled initializeRoomSecurity
        await Future<void>.delayed(const Duration(milliseconds: 900));
        expect(notifier.state, E2eeRoomStatus.groupE2eeReady);
        expect(notifier.state, isNot(E2eeRoomStatus.peerMissingKey));
      },
    );

    test('structural_guards_for_identity_publish_room_status_and_bg_listener',
        () {
      final distSrc = File(
        'lib/data/services/group_key_distribution_service.dart',
      ).readAsStringSync();
      expect(
        distSrc,
        contains(".update({'ed25519_identity_key': pubB64})"),
      );
      expect(
        distSrc,
        contains(".select('ed25519_identity_key')"),
      );
      expect(distSrc, contains('if (persistedKey != pubB64)'));
      expect(distSrc, contains('forceServerCheck: true'));

      final statusSrc = File(
        'lib/features/chat/providers/e2ee_room_status_provider.dart',
      ).readAsStringSync();
      expect(statusSrc, contains('int _initGeneration = 0;'));
      expect(statusSrc, contains('++_initGeneration;'));
      expect(statusSrc, contains('if (isStale() || _isGroup) return;'));

      final listenerSrc = File(
        'lib/features/chat/providers/message_notification_listener.dart',
      ).readAsStringSync();
      expect(
        listenerSrc,
        contains('on GroupE2eeMissingSenderStateException catch (e)'),
      );
      expect(listenerSrc, contains('requestSenderKeyFromMember('));
    });

    test(
      'mekaar_team_2026_12_23_flipflop_plaintext_vs_unrecoverable',
      () async {
        final aliceStore = InMemorySenderKeyStore();
        final aliceE2ee = GroupE2eeService(store: aliceStore);
        final bobStore = InMemorySenderKeyStore();
        final bobE2ee = GroupE2eeService(store: bobStore);
        final aliceIdKey = await aliceE2ee.getOrGenerateIdentityKeyPair(
          userId: 'alice',
        );
        final aliceIdPubB64 = base64Encode(
          (await aliceIdKey.extractPublicKey()).bytes,
        );

        const groupId = 'group-mekaar-team';
        final aliceDist = GroupKeyDistributionService(
          senderKeyStore: aliceStore,
          groupE2eeService: aliceE2ee,
          identityKeyResolver: (id) async =>
              id == 'alice' ? aliceIdPubB64 : null,
        );
        final bobDist = GroupKeyDistributionService(
          senderKeyStore: bobStore,
          groupE2eeService: bobE2ee,
          identityKeyResolver: (id) async =>
              id == 'alice' ? aliceIdPubB64 : null,
          membershipVerifier: (_, _, _) async => true,
        );

        final aliceRecord = await aliceE2ee.generateSenderKey(
          groupId,
          keyId: 1,
        );
        final skdm = await aliceDist.buildSignedSkdm(
          aliceRecord,
          'alice',
          identityKeyPair: aliceIdKey,
        );
        expect(
          await bobDist.verifyAndProcessSkdm(
            skdm,
            expectedSenderId: 'alice',
            currentUserId: 'bob',
          ),
          isTrue,
        );

        final env = await aliceE2ee.encryptGroupMessage(
          groupId: groupId,
          senderId: 'alice',
          plaintext: 'Hmmm',
        );
        final now = DateTime.parse('2026-12-23T16:09:00Z');
        final rawMsg = Message(
          id: 'msg-hmmm-1',
          roomId: groupId,
          senderId: 'alice',
          content: env.toJsonString(),
          type: MessageType.text,
          isEncrypted: true,
          createdAt: now,
          updatedAt: now,
        );

        final localDb = <String, Message>{};
        final repo = ChatRepository(SupabaseService());
        repo.groupE2eeServiceOverrideForTest = bobE2ee;
        repo.loadLocalMessageOverrideForTest = (id) async => localDb[id];
        repo.saveLocalMessageOverrideForTest = (m) async {
          localDb[m.id] = m;
        };

        // 3 concurrent callers (notification listener, processBatch, inbox preview)
        // must coalesce into 1 decrypt and advance ratchet exactly once.
        final results = await Future.wait([
          repo.decryptGroupMessageOnce(roomId: groupId, msg: rawMsg),
          repo.decryptGroupMessageOnce(roomId: groupId, msg: rawMsg),
          repo.decryptGroupMessageOnce(roomId: groupId, msg: rawMsg),
        ]);
        expect(results, everyElement('Hmmm'));
        expect((await bobStore.getSenderState(groupId, 'alice', 1))!.counter, 1);
        expect(localDb['msg-hmmm-1']?.content, 'Hmmm');

        // Simulate app restart (fresh repository with empty RAM cache) backed by SQLite.
        final restartedRepo = ChatRepository(SupabaseService());
        restartedRepo.groupE2eeServiceOverrideForTest = bobE2ee;
        restartedRepo.loadLocalMessageOverrideForTest = (id) async => localDb[id];
        restartedRepo.saveLocalMessageOverrideForTest = (m) async {
          localDb[m.id] = m;
        };
        final afterRestart = await restartedRepo.decryptGroupMessageOnce(
          roomId: groupId,
          msg: rawMsg,
        );
        expect(afterRestart, 'Hmmm');

        // Anti-overwrite guard: group failure/pending sentinels must never clobber valid plaintext.
        final existingPlain = rawMsg.copyWith(content: 'Hmmm');
        for (final sentinel in [
          GroupE2eeService.unrecoverableCounterSentinel,
          GroupE2eeService.pendingKeySentinel,
          GroupE2eeService.undecryptableSentinel,
        ]) {
          final res = ChatRepository.resolvePoolMessageUpdate(
            incoming: rawMsg.copyWith(content: sentinel),
            existing: existingPlain,
            cachedPlaintext: 'Hmmm',
          );
          expect(res.messageToStore, isNull);
          expect(res.shouldRemove, isFalse);
          expect(res.shouldPersist, isFalse);
        }

        // If existing is missing but RAM cache holds valid plaintext, restore it.
        final restored = ChatRepository.resolvePoolMessageUpdate(
          incoming: rawMsg.copyWith(
            content: GroupE2eeService.unrecoverableCounterSentinel,
          ),
          existing: null,
          cachedPlaintext: 'Hmmm',
        );
        expect(restored.messageToStore?.content, 'Hmmm');
        expect(restored.shouldRemove, isFalse);
      },
    );

    test(
      'structural_single_decrypt_door_shared_sync_and_scroll_guards',
      () {
        final directCallers = <String>[];
        for (final entity in Directory('lib').listSync(recursive: true)) {
          if (entity is! File || !entity.path.endsWith('.dart')) continue;
          final normalized = entity.path.replaceAll('\\', '/');
          final content = entity.readAsStringSync();
          if (content.contains('.decryptGroupMessage(')) {
            directCallers.add(normalized);
          }
        }
        expect(directCallers, ['lib/data/repositories/chat_repository.dart']);

        final chatRepoSrc = File(
          'lib/data/repositories/chat_repository.dart',
        ).readAsStringSync();
        expect(
          '.decryptGroupMessage('.allMatches(chatRepoSrc).length,
          1,
        );

        final distSrc = File(
          'lib/data/services/group_key_distribution_service.dart',
        ).readAsStringSync();
        expect(distSrc, contains('Future<int>? _inFlightControlSync;'));
        expect(distSrc, isNot(contains('bool _isSyncingControlMessages')));

        final chatScreenSrc = File(
          'lib/features/chat/screens/chat_screen.dart',
        ).readAsStringSync();
        final jumpIdx = chatScreenSrc.indexOf('void _tryJumpToOldestUnread');
        final jumpSection = chatScreenSrc.substring(jumpIdx, jumpIdx + 1200);
        expect(jumpSection, contains('_composerFocusNode.hasFocus'));
        final postFrameIdx = jumpSection.indexOf('addPostFrameCallback');
        expect(
          jumpSection.indexOf('_composerFocusNode.hasFocus', postFrameIdx),
          greaterThan(postFrameIdx),
        );

        final autoScrollIdx = chatScreenSrc.indexOf(
          'final lastIsFromSelf = nextList.last.senderId == currentUserId;',
        );
        expect(autoScrollIdx, greaterThan(0));
        final autoScrollSection = chatScreenSrc.substring(
          autoScrollIdx,
          autoScrollIdx + 280,
        );
        expect(
          autoScrollSection,
          isNot(contains('_composerFocusNode.hasFocus')),
        );
      },
    );
  });
}
