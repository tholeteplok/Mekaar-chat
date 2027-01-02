import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/group_skdm_models.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/protocol_v2_decryption_coordinator.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeDirectChatRepo implements ChatRepository {
  final List<({String roomId, String content})> sentMessages = [];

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
    sentMessages.add((roomId: roomId, content: content));
    final now = DateTime.parse('2027-01-01T10:00:00Z');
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

class _FailableMemStorage extends FlutterSecureStorage {
  final Map<String, String> data = {};
  final Set<String> failWriteKeys = {};
  bool failNextPrivKeyWrite = false;
  bool failNextPendingWrite = false;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async =>
      data[key];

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
  }) async {
    if (failWriteKeys.contains(key)) {
      throw StateError('storage_write_failed:$key');
    }
    if (failNextPrivKeyWrite && key.contains('e2ee_identity_')) {
      failNextPrivKeyWrite = false;
      throw StateError('priv_key_write_failed');
    }
    if (failNextPendingWrite && key.contains('e2ee_pub_pending_v1_')) {
      failNextPendingWrite = false;
      throw StateError('pending_write_failed');
    }
    if (value == null) {
      data.remove(key);
    } else {
      data[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    data.remove(key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    E2eeService.instance.resetCacheForTest();
  });

  tearDown(() {
    E2eeService.instance.resetCacheForTest();
  });

  test('skdm_auto_reply_identity_unpublished_not_processed', () async {
    final store = InMemorySenderKeyStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _FakeDirectChatRepo();
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    );
    service.identityKeyPublisherOverrideForTest = (_, _) async => false;
    // C17: auto-reply hanya keyId yang masih dimiliki.
    await e2ee.generateSenderKey('grp-d1c', keyId: 1);

    final req = SenderKeyRequest(
      groupId: 'grp-d1c',
      requesterId: 'bob',
      targetSenderId: 'alice',
      keyId: 1,
      requestedAt: DateTime.parse('2027-01-01T10:00:00Z'),
    );
    final content = jsonEncode({
      'type': GroupKeyDistributionService.controlTypeSkRequest,
      'payload': req.toJson(),
    });

    final result = await service.handleIncomingSystemControlMessageDetailed(
      rawContent: content,
      senderId: 'bob',
      currentUserId: 'alice',
    );
    expect(result.outcome, SystemControlProcessOutcome.transientFailure);
    expect(result.reason, SkdmFailureReason.identityKeyMissing);
    expect(repo.sentMessages, isEmpty);
    final record = await store.getOurSenderKey('grp-d1c');
    expect(
      (await store.getHolderLedger('grp-d1c', record!.keyId)).holders,
      isNot(contains('bob')),
    );
  });

  test('group_send_identity_unpublished_does_not_encrypt_or_advance_marker',
      () async {
    final store = InMemorySenderKeyStore();
    var threw = false;
    try {
      await ChatRepository.ensureSenderKeyDistributedBeforeEncrypt(
        roomId: 'grp-d1e',
        currentUserId: 'alice',
        store: store,
        fetchActiveMemberIds: () async => ['alice', 'bob'],
        distributeToMembers: (_) async {
          throw StateError('ed25519_identity_key unpublished');
        },
      );
    } on StateError {
      threw = true;
    }
    expect(threw, isTrue);
    expect(await store.getOurSenderKey('grp-d1e'), isNull);
  });

  test('rotate_and_rekey_identity_unpublished_not_recorded_success', () async {
    final store = InMemorySenderKeyStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _FakeDirectChatRepo();
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    );
    service.identityKeyPublisherOverrideForTest = (_, _) async => false;

    const groupId = 'grp-d1fgi';
    final recInit = await e2ee.generateSenderKey(groupId, keyId: 1);
    await store.recordDistributionIntent(
      groupId,
      recInit.keyId,
      ['bob', 'carol'],
      expectedSigningPublicKeyBytes: recInit.signingPublicKeyBytes,
    );
    await store.confirmDistributionSent(
      groupId,
      recInit.keyId,
      ['bob', 'carol'],
      expectedSigningPublicKeyBytes: recInit.signingPublicKeyBytes,
    );

    // 1. D1f: rotateAndDistributeSenderKey wajib throw dan tidak mengirim SKDM.
    await expectLater(
      service.rotateAndDistributeSenderKey(
        groupId: groupId,
        currentUserId: 'alice',
        memberUserIds: const ['alice', 'bob', 'carol'],
      ),
      throwsA(isA<StateError>()),
    );
    expect(repo.sentMessages, isEmpty);

    // 2. D1g: shrink rekey gagal -> return false, tidak ada pemegang baru di ledger.
    final keyAfterRotate = await store.getOurSenderKey(groupId);
    final shrunk = await service.checkAndRekeyIfMembershipShrunk(
      groupId: groupId,
      currentUserId: 'alice',
      currentMemberIds: const ['alice', 'bob'],
    );
    expect(shrunk, isFalse);
    expect(repo.sentMessages, isEmpty);
    expect(
      (await store.getHolderLedger(groupId, keyAfterRotate!.keyId)).holders,
      isEmpty,
    );

    // 3. D1i: anggota baru ditambahkan namun unpublished -> tidak ada intent/sent untuk dave.
    final activeKey = await store.getOurSenderKey(groupId);
    await store.recordDistributionIntent(
      groupId,
      activeKey!.keyId,
      ['bob'],
      expectedSigningPublicKeyBytes: activeKey.signingPublicKeyBytes,
    );
    await store.confirmDistributionSent(
      groupId,
      activeKey.keyId,
      ['bob'],
      expectedSigningPublicKeyBytes: activeKey.signingPublicKeyBytes,
    );
    final addedRes = await service.checkAndRekeyIfMembershipShrunk(
      groupId: groupId,
      currentUserId: 'alice',
      currentMemberIds: const ['alice', 'bob', 'dave'],
    );
    expect(addedRes, isFalse);
    expect(repo.sentMessages, isEmpty);
    expect(
      (await store.getHolderLedger(groupId, activeKey.keyId)).holders,
      {'bob'},
    );

    // 4. D1h: rekeyGroupOnMembershipChange mengembalikan report gagal jujur.
    final rekeyReport = await service.rekeyGroupOnMembershipChange(
      groupId: groupId,
      currentUserId: 'alice',
      remainingMemberIds: const ['alice', 'bob'],
      excludedMemberId: 'carol',
    );
    expect(rekeyReport.identityPublished, isFalse);
    expect(rekeyReport.hasAnyFailure, isTrue);
    expect(repo.sentMessages, isEmpty);
  });

  test('skdm_distribution_excludes_member_removed_after_caller_snapshot',
      () async {
    final store = InMemorySenderKeyStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _FakeDirectChatRepo();
    final activeMembers = {'alice', 'bob'}; // carol sudah dikeluarkan sesudah snapshot pemanggil
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, target, sender) async =>
          activeMembers.contains(target) && activeMembers.contains(sender),
    );
    service.identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-d2a';
    final record = await e2ee.generateSenderKey(groupId, keyId: 1);

    final report = await service.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob', 'carol'],
      forceResend: true,
    );
    expect(report.identityPublished, isTrue);
    expect(report.succeeded, 1);
    expect(report.failed, 1);
    expect(report.failedMemberIds, contains('carol'));
    expect(repo.sentMessages.length, 1);
    expect(repo.sentMessages.first.roomId, 'direct_bob');
    final ledger = await store.getHolderLedger(groupId, record.keyId);
    expect(ledger.sent, contains('bob'));
    expect(ledger.holders, isNot(contains('carol')));
  });

  test('skdm_auto_reply_membership_rechecked_before_send', () async {
    final store = InMemorySenderKeyStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _FakeDirectChatRepo();
    var checkCount = 0;
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async {
        checkCount++;
        // Cek awal lulus, cek ulang tepat sebelum kirim mendeteksi ex-member!
        return checkCount == 1;
      },
    );
    service.identityKeyPublisherOverrideForTest = (_, _) async => true;
    await e2ee.generateSenderKey('grp-d2c', keyId: 1);

    final req = SenderKeyRequest(
      groupId: 'grp-d2c',
      requesterId: 'bob',
      targetSenderId: 'alice',
      keyId: 1,
      requestedAt: DateTime.parse('2027-01-01T10:00:00Z'),
    );
    final content = jsonEncode({
      'type': GroupKeyDistributionService.controlTypeSkRequest,
      'payload': req.toJson(),
    });

    final result = await service.handleIncomingSystemControlMessageDetailed(
      rawContent: content,
      senderId: 'bob',
      currentUserId: 'alice',
    );
    expect(checkCount, 2);
    expect(result.outcome, SystemControlProcessOutcome.permanentReject);
    expect(result.reason, SkdmFailureReason.membershipDenied);
    expect(repo.sentMessages, isEmpty);
  });

  test('outbound_control_retry_epoch_stops_next_item_after_logout', () async {
    final chatRepo = ChatRepository(SupabaseService());
    final now = DateTime.parse('2027-01-01T10:00:00Z');
    final executedIds = <String>[];
    final firstGate = Completer<void>();

    chatRepo.getOutboundControlResendRequestStateOverrideForTest =
        (_) async => null;
    chatRepo.upsertOutboundControlResendRequestStateOverrideForTest = ({
      required requestMsgId,
      required controlMsgId,
      required status,
    }) async {};
    chatRepo.deleteOutboundControlResendRequestStateOverrideForTest =
        (_) async {};
    chatRepo.isOwnOutboundControlMessageOverrideForTest =
        ({required roomId, required controlMsgId, required currentUserId}) async =>
            true;
    chatRepo.loadOutboundControlResendMetaOverrideForTest =
        (_) async => throw StateError('transient_meta');

    Message makeReq(String id) => Message(
          id: id,
          roomId: 'r-1',
          senderId: 'bob',
          content: GroupE2eeService.groupResendRequestText,
          replyToId: 'ctrl-$id',
          type: MessageType.text,
          createdAt: now,
          updatedAt: now,
        );

    // Antrekan 2 item retry.
    await chatRepo.handleIncomingResendRequestIfOutboundControl(
      roomId: 'r-1',
      requestMsg: makeReq('req-1'),
      currentUserId: 'alice',
    );
    await chatRepo.handleIncomingResendRequestIfOutboundControl(
      roomId: 'r-1',
      requestMsg: makeReq('req-2'),
      currentUserId: 'alice',
    );
    expect(chatRepo.pendingOutboundControlResendRetryIds, {'req-1', 'req-2'});

    // Siapkan handler yang menahan req-1.
    chatRepo.getOutboundControlResendRequestStateOverrideForTest = (reqId) async {
      executedIds.add(reqId);
      if (reqId == 'req-1') {
        await firstGate.future;
      }
      return (
        requestMsgId: reqId,
        controlMsgId: 'ctrl-$reqId',
        status: 'completed',
        updatedAtUtc: now,
      );
    };

    final retryFuture = chatRepo.retryPendingOutboundControlResends();
    await Future<void>.delayed(Duration.zero);
    expect(executedIds, ['req-1']);

    // Logout/clear di tengah item pertama -> item kedua TIDAK boleh dieksekusi.
    chatRepo.clearOutboundControlResendMemoryState();
    firstGate.complete();
    await retryFuture;

    expect(executedIds, ['req-1']);
  });

  test('outbound_control_retry_not_rescheduled_after_clear', () async {
    final chatRepo = ChatRepository(SupabaseService());
    final now = DateTime.parse('2027-01-01T10:00:00Z');
    final metaEntered = Completer<void>();
    final metaGate = Completer<void>();

    chatRepo.getOutboundControlResendRequestStateOverrideForTest =
        (_) async => null;
    chatRepo.upsertOutboundControlResendRequestStateOverrideForTest = ({
      required requestMsgId,
      required controlMsgId,
      required status,
    }) async {};
    chatRepo.deleteOutboundControlResendRequestStateOverrideForTest =
        (_) async {};
    chatRepo.loadOutboundControlResendMetaOverrideForTest = (_) async {
      if (!metaEntered.isCompleted) metaEntered.complete();
      await metaGate.future;
      throw StateError('transient_after_clear');
    };

    final req = Message(
      id: 'req-after-clear',
      roomId: 'r-1',
      senderId: 'bob',
      content: GroupE2eeService.groupResendRequestText,
      replyToId: 'ctrl-x',
      type: MessageType.text,
      createdAt: now,
      updatedAt: now,
    );

    final inFlight = chatRepo.handleIncomingResendRequestIfOutboundControl(
      roomId: 'r-1',
      requestMsg: req,
      currentUserId: 'alice',
    );
    await metaEntered.future;

    chatRepo.clearOutboundControlResendMemoryState();
    metaGate.complete();
    final res = await inFlight;

    expect(res, isFalse);
    expect(chatRepo.pendingOutboundControlResendRetryIds, isEmpty);
  });

  test('identity_private_key_write_failure_does_not_poison_ensure_identity',
      () async {
    final storage = _FailableMemStorage()..failNextPrivKeyWrite = true;
    final e2ee = E2eeService.instance
      ..secureStorageOverrideForTest = storage
      ..currentUserIdOverrideForTest = 'alice-d4a'
      ..skipCleanSlateCheckForTest = true
      ..fetchOwnProfileRowOverrideForTest = ((_) async => null)
      ..updateOwnProfileRowOverrideForTest = ((_, patch) async => patch);

    // Panggilan #1 gagal menulis kunci privat -> status storageError, tidak meracuni state.
    await e2ee.ensureIdentity();
    expect(
      e2ee.identityStatusNotifier.value.status,
      OwnIdentitySyncStatus.storageError,
    );
    expect(e2ee.myPublicKeyB64, isNull);

    // Panggilan #2 harus mencoba lagi (bukan return dini) dan berhasil.
    await e2ee.ensureIdentity();
    expect(e2ee.myPublicKeyB64, isNotNull);
    expect(storage.data.keys.any((k) => k.contains('alice-d4a')), isTrue);
  });

  test('identity_pending_flag_write_failure_keeps_publish_pending_retryable',
      () async {
    final storage = _FailableMemStorage()..failNextPendingWrite = true;
    var publishCalls = 0;
    final e2ee = E2eeService.instance
      ..secureStorageOverrideForTest = storage
      ..currentUserIdOverrideForTest = 'alice-d4pending'
      ..skipCleanSlateCheckForTest = true
      ..fetchOwnProfileRowOverrideForTest = ((_) async => null)
      ..updateOwnProfileRowOverrideForTest = ((_, patch) async {
        publishCalls++;
        return patch;
      });

    // Panggilan #1: kunci privat tersimpan, flag pending gagal ditulis -> status publishPending.
    await e2ee.ensureIdentity();
    expect(e2ee.myPublicKeyB64, isNotNull);
    expect(
      e2ee.identityStatusNotifier.value.status,
      OwnIdentitySyncStatus.publishPending,
    );

    // Panggilan #2 dalam proses yang sama harus me-retry publish.
    await e2ee.ensureIdentity();
    expect(publishCalls, greaterThanOrEqualTo(1));
  });

  test('force_reset_storage_failure_leaves_identity_retryable', () async {
    final storage = _FailableMemStorage()..failNextPrivKeyWrite = true;
    final e2ee = E2eeService.instance
      ..secureStorageOverrideForTest = storage
      ..currentUserIdOverrideForTest = 'alice-d4c'
      ..skipCleanSlateCheckForTest = true
      ..fetchOwnProfileRowOverrideForTest = ((_) async => null)
      ..updateOwnProfileRowOverrideForTest = ((_, patch) async => patch);

    await expectLater(
      e2ee.forceResetIdentity(
        userIdForTest: 'alice-d4c',
        profilePatchForTest: (uid, patch) async => {
          'id': uid,
          'last_security_event': patch['last_security_event'],
          'e2ee_key_backup': null,
        },
        deleteLocalKeyForTest: (_) async {},
        resetGroupIdentityForTest: (_) async {},
      ),
      throwsA(isA<StateError>()),
    );
    expect(e2ee.myPublicKeyB64, isNull);
    expect(
      e2ee.identityStatusNotifier.value.status,
      OwnIdentitySyncStatus.storageError,
    );

    // Pemanggilan ensureIdentity berikutnya bisa pulih/mencoba ulang.
    await e2ee.ensureIdentity();
    expect(e2ee.myPublicKeyB64, isNotNull);
  });

  test('zone_escaped_timer_after_lock_release_queues_behind_current_holder',
      () async {
    final coordinator = ProtocolV2DecryptionCoordinator();
    final events = <String>[];
    final holderGate = Completer<void>();
    final escapedDone = Completer<void>();
    Timer? escapedTimer;

    await coordinator.runPeerSerialized(
      peerUserId: 'peer-z',
      action: () async {
        events.add('first_start');
        // Timer lolos membawa Zone lama, dijalankan SESUDAH lock pertama dilepas.
        escapedTimer = Timer(const Duration(milliseconds: 25), () {
          unawaited(
            coordinator
                .runPeerSerialized(
                  peerUserId: 'peer-z',
                  action: () async {
                    events.add('escaped_enter');
                  },
                )
                .then((_) => escapedDone.complete()),
          );
        });
        events.add('first_end');
      },
    );

    // Pemegang kedua mengambil lock sebelum Timer lolos berjalan.
    final secondFuture = coordinator.runPeerSerialized(
      peerUserId: 'peer-z',
      action: () async {
        events.add('second_start');
        await holderGate.future;
        events.add('second_end');
      },
    );

    await Future<void>.delayed(const Duration(milliseconds: 60));
    // Callback lolos WAJIB antre di belakang pemegang kedua (belum masuk).
    expect(events, ['first_start', 'first_end', 'second_start']);

    holderGate.complete();
    await Future.wait([secondFuture, escapedDone.future]);
    escapedTimer?.cancel();

    expect(
      events,
      ['first_start', 'first_end', 'second_start', 'second_end', 'escaped_enter'],
    );
  });

  test('nested_awaited_peer_serialized_still_reentrant_without_deadlock',
      () async {
    final coordinator = ProtocolV2DecryptionCoordinator();
    final events = <String>[];

    await coordinator.runPeerSerialized(
      peerUserId: 'peer-reentrant',
      action: () async {
        events.add('outer_start');
        await coordinator.runPeerSerialized(
          peerUserId: 'peer-reentrant',
          action: () async {
            events.add('inner');
          },
        );
        events.add('outer_end');
      },
    ).timeout(const Duration(seconds: 2));

    expect(events, ['outer_start', 'inner', 'outer_end']);
  });
}
