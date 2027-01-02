import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/group_skdm_models.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/chat/providers/app_realtime_listener.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SelectiveDirectChatRepo implements ChatRepository {
  final List<({String roomId, String content})> sentMessages = [];
  final Set<String> failRooms = {};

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
    if (failRooms.contains(roomId)) {
      throw StateError('send_failed:$roomId');
    }
    sentMessages.add((roomId: roomId, content: content));
    final now = DateTime.parse('2027-01-01T11:30:00Z');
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  test('skdm_detailed_no_pending_targets_identity_unpublished_report_false',
      () async {
    final store = InMemorySenderKeyStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _SelectiveDirectChatRepo();
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => false;

    const groupId = 'grp-r1a';
    final rec = await e2ee.generateSenderKey(groupId, keyId: 1);
    await store.recordDistributionIntent(
      groupId,
      rec.keyId,
      ['bob'],
      expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes,
    );
    await store.confirmDistributionSent(
      groupId,
      rec.keyId,
      ['bob'],
      expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes,
    );

    // Tidak ada pending target (bob sudah terdistribusi), tapi identitas belum terbit.
    final report = await service.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob'],
    );
    expect(report.identityPublished, isFalse);
    expect(report.hasAnyFailure, isTrue);
    expect(report.allSucceeded, isFalse);
    expect(repo.sentMessages, isEmpty);

    // Target kosong (solo) dengan identitas belum terbit juga tetap gagal jujur.
    final emptyReport = await service.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice'],
    );
    expect(emptyReport.identityPublished, isFalse);
    expect(emptyReport.hasAnyFailure, isTrue);
    expect(repo.sentMessages, isEmpty);
  });

  test('group_send_fast_path_identity_unpublished_does_not_encrypt', () async {
    final store = InMemorySenderKeyStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _SelectiveDirectChatRepo();
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => false;

    const groupId = 'grp-r1b-fast';
    final rec = await e2ee.generateSenderKey(groupId, keyId: 1);
    await store.recordDistributionIntent(
      groupId,
      rec.keyId,
      const ['bob'],
      expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes,
    );
    await store.confirmDistributionSent(
      groupId,
      rec.keyId,
      const ['bob'],
      expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes,
    );

    var encryptCalls = 0;
    Future<void> sendGroupMessageSimulated() async {
      await ChatRepository.ensureSenderKeyDistributedBeforeEncrypt(
        roomId: groupId,
        currentUserId: 'alice',
        store: store,
        fetchActiveMemberIds: () async => const ['alice', 'bob'],
        // Jalankan closure produksi report -> throw (bukan callback yang melempar sendiri).
        distributeToMembers: (peers) =>
            ChatRepository.distributeOrThrowForGroupSend(
          distributionService: service,
          roomId: groupId,
          currentUserId: 'alice',
          memberIds: peers,
        ),
      );
      encryptCalls++;
    }

    // C13: kegagalan distribusi terstruktur menyebut sebab, bukan StateError generik.
    await expectLater(
      sendGroupMessageSimulated(),
      throwsA(isA<GroupSenderKeyDistributionException>()),
    );
    expect(encryptCalls, 0);
    expect(repo.sentMessages, isEmpty);
  });

  test('group_send_new_member_outside_marker_distributed_before_encrypt',
      () async {
    final store = InMemorySenderKeyStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _SelectiveDirectChatRepo();
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-r1b-new';
    final rec = await e2ee.generateSenderKey(groupId, keyId: 1);
    // Ledger lama hanya memuat bob (sent).
    await store.recordDistributionIntent(
      groupId,
      rec.keyId,
      const ['bob'],
      expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes,
    );
    await store.confirmDistributionSent(
      groupId,
      rec.keyId,
      const ['bob'],
      expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes,
    );

    var encryptCalls = 0;
    await ChatRepository.ensureSenderKeyDistributedBeforeEncrypt(
      roomId: groupId,
      currentUserId: 'alice',
      store: store,
      // carol sudah bergabung di server di luar ledger lokal.
      fetchActiveMemberIds: () async => const ['alice', 'bob', 'carol'],
      distributeToMembers: (peers) =>
          ChatRepository.distributeOrThrowForGroupSend(
        distributionService: service,
        roomId: groupId,
        currentUserId: 'alice',
        memberIds: peers,
      ),
    );
    encryptCalls++;

    expect(encryptCalls, 1);
    expect(repo.sentMessages.map((m) => m.roomId).toList(), ['direct_carol']);
    final ledger = await store.getHolderLedger(groupId, rec.keyId);
    expect(ledger.sent, containsAll(['bob', 'carol']));
    expect(ledger.holders, {'bob', 'carol'});
  });

  test('add_group_participants_marker_not_advanced_before_distribution_success',
      () async {
    final store = InMemorySenderKeyStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _SelectiveDirectChatRepo();
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => false;

    const groupId = 'grp-r2a';
    final rec = await e2ee.generateSenderKey(groupId, keyId: 1);
    await store.recordDistributionIntent(
      groupId,
      rec.keyId,
      const ['bob'],
      expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes,
    );
    await store.confirmDistributionSent(
      groupId,
      rec.keyId,
      const ['bob'],
      expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes,
    );

    final failedReport = await ChatRepository.distributeToAddedGroupParticipants(
      distributionService: service,
      roomId: groupId,
      currentUserId: 'alice',
      addedIds: const ['carol'],
    );
    expect(failedReport.identityPublished, isFalse);
    expect(failedReport.hasAnyFailure, isTrue);
    expect(repo.sentMessages, isEmpty);
    expect((await store.getHolderLedger(groupId, 1)).holders, {'bob'});

    // Saat identitas terbit, percobaan ulang mengirim ke carol dan mencatat ledger.
    service.identityKeyPublisherOverrideForTest = (_, _) async => true;
    final okReport = await ChatRepository.distributeToAddedGroupParticipants(
      distributionService: service,
      roomId: groupId,
      currentUserId: 'alice',
      addedIds: const ['carol'],
    );
    expect(okReport.allSucceeded, isTrue);
    expect(okReport.succeededMemberIds, ['carol']);
    expect(repo.sentMessages.map((m) => m.roomId).toList(), ['direct_carol']);
    expect((await store.getHolderLedger(groupId, 1)).sent, {'bob', 'carol'});
  });

  test('realtime_new_member_marker_not_advanced_before_distribution_success',
      () async {
    final store = InMemorySenderKeyStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _SelectiveDirectChatRepo();
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => false;

    const groupId = 'grp-r2b';
    final rec = await e2ee.generateSenderKey(groupId, keyId: 1);
    await store.recordDistributionIntent(
      groupId,
      rec.keyId,
      const ['bob'],
      expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes,
    );
    await store.confirmDistributionSent(
      groupId,
      rec.keyId,
      const ['bob'],
      expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes,
    );

    // Event realtime #1 saat identitas belum terbit -> ledger TIDAK boleh maju.
    final r1 = await AppRealtimeListener.syncRealtimeNewGroupMember(
      roomId: groupId,
      profileId: 'carol',
      currentUserId: 'alice',
      distributionService: service,
    );
    expect(r1.identityPublished, isFalse);
    expect(r1.hasAnyFailure, isTrue);
    expect(repo.sentMessages, isEmpty);
    expect((await store.getHolderLedger(groupId, 1)).holders, {'bob'});

    // Event realtime #2 sesudah identitas terbit -> tidak early-return, langsung mengirim.
    service.identityKeyPublisherOverrideForTest = (_, _) async => true;
    final r2 = await AppRealtimeListener.syncRealtimeNewGroupMember(
      roomId: groupId,
      profileId: 'carol',
      currentUserId: 'alice',
      distributionService: service,
    );
    expect(r2.allSucceeded, isTrue);
    expect(r2.succeededMemberIds, ['carol']);
    expect(repo.sentMessages.map((m) => m.roomId).toList(), ['direct_carol']);
    expect((await store.getHolderLedger(groupId, 1)).sent, {'bob', 'carol'});
  });

  test('membership_query_empty_rows_is_transient_not_permanent', () async {
    final store = InMemorySenderKeyStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _SelectiveDirectChatRepo();
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
    )
      ..identityKeyPublisherOverrideForTest = ((_, _) async => true)
      // Latih pemetaan baris kosong produksi (tanpa verifier injeksi).
      ..membershipRowsFetcherForTest = ((_, _, _) async => const []);

    final req = SenderKeyRequest(
      groupId: 'grp-r3a',
      requesterId: 'bob',
      targetSenderId: 'alice',
      keyId: 1,
      requestedAt: DateTime.parse('2027-01-01T11:30:00Z'),
    );
    final raw = jsonEncode({
      'type': GroupKeyDistributionService.controlTypeSkRequest,
      'payload': req.toJson(),
    });

    final emptyRes = await service.handleIncomingSystemControlMessageDetailed(
      senderId: 'bob',
      currentUserId: 'alice',
      rawContent: raw,
    );
    expect(emptyRes.outcome, SystemControlProcessOutcome.transientFailure);
    expect(emptyRes.reason, SkdmFailureReason.membershipCheckTransient);
    expect(repo.sentMessages, isEmpty);

    // Tepat satu baris ada (bob absen) -> terkonfirmasi bukan anggota -> permanentReject.
    service.membershipRowsFetcherForTest = (_, _, _) async => const [
          {'profile_id': 'alice'},
        ];
    final deniedRes = await service.handleIncomingSystemControlMessageDetailed(
      senderId: 'bob',
      currentUserId: 'alice',
      rawContent: raw,
    );
    expect(deniedRes.outcome, SystemControlProcessOutcome.permanentReject);
    expect(deniedRes.reason, SkdmFailureReason.membershipDenied);
    expect(repo.sentMessages, isEmpty);
  });

  test('meta_skdm_membership_empty_rows_retries_not_terminal', () async {
    final chatRepo = ChatRepository(SupabaseService());
    addTearDown(chatRepo.clearOutboundControlResendMemoryState);
    final now = DateTime.parse('2027-01-01T11:30:00Z');
    var deleteCalls = 0;

    chatRepo.getOutboundControlResendRequestStateOverrideForTest =
        (_) async => null;
    chatRepo.upsertOutboundControlResendRequestStateOverrideForTest = ({
      required requestMsgId,
      required controlMsgId,
      required status,
    }) async {};
    chatRepo.deleteOutboundControlResendRequestStateOverrideForTest =
        (_) async {
      deleteCalls++;
    };
    chatRepo.loadOutboundControlResendMetaOverrideForTest = (id) async => (
          controlMsgId: id,
          roomId: 'room-1',
          kind: 'skdm',
          targetId: 'grp-r3b',
          payloadJson: null,
        );
    // Latih pemetaan baris kosong produksi pada jalur meta-SKDM.
    chatRepo.activeGroupMemberRowsOverrideForTest = ({
      required groupId,
      required currentUserId,
      required peerUserId,
    }) async =>
        const [];

    final req = Message(
      id: 'req-empty-meta',
      roomId: 'room-1',
      senderId: 'bob',
      content: GroupE2eeService.groupResendRequestText,
      replyToId: 'ctrl-meta-1',
      type: MessageType.text,
      createdAt: now,
      updatedAt: now,
    );

    final ok = await chatRepo.handleIncomingResendRequestIfOutboundControl(
      roomId: 'room-1',
      requestMsg: req,
      currentUserId: 'alice',
    );
    expect(ok, isFalse);
    // State tidak boleh dihapus sebagai terminal dan item dijadwalkan retry.
    expect(deleteCalls, 0);
    expect(
      chatRepo.pendingOutboundControlResendRetryIds,
      contains('req-empty-meta'),
    );

    // Tepat satu baris ada -> penolakan permanen sah dan state dihapus.
    chatRepo.clearOutboundControlResendMemoryState();
    chatRepo.activeGroupMemberRowsOverrideForTest = ({
      required groupId,
      required currentUserId,
      required peerUserId,
    }) async =>
        const [
          {'profile_id': 'alice'},
        ];
    final denied = await chatRepo.handleIncomingResendRequestIfOutboundControl(
      roomId: 'room-1',
      requestMsg: req,
      currentUserId: 'alice',
    );
    expect(denied, isFalse);
    expect(deleteCalls, 1);
    expect(chatRepo.pendingOutboundControlResendRetryIds, isEmpty);
  });

  test('partial_distribution_recipient_recorded_then_removal_triggers_rekey',
      () async {
    final store = InMemorySenderKeyStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _SelectiveDirectChatRepo()..failRooms.add('direct_carol');
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-r4a';
    final rec1 = await e2ee.generateSenderKey(groupId, keyId: 1);

    final report = await service.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob', 'carol'],
      forceResend: true,
    );
    expect(report.identityPublished, isTrue);
    expect(report.hasAnyFailure, isTrue);
    expect(report.succeededMemberIds, ['bob']);
    expect(report.failedMemberIds, ['carol']);
    // bob (penerima berhasil) tercatat sent di ledger, carol (gagal) TIDAK tercatat.
    final ledger = await store.getHolderLedger(groupId, rec1.keyId);
    expect(ledger.sent, {'bob'});
    expect(ledger.holders, contains('bob'));

    // Saat bob dikeluarkan, shrink terdeteksi dan memicu rekey ke keyId baru.
    repo.failRooms.clear();
    final rekeyed = await service.checkAndRekeyIfMembershipShrunk(
      groupId: groupId,
      currentUserId: 'alice',
      currentMemberIds: const ['alice', 'carol'],
    );
    expect(rekeyed, isTrue);
    final rec2 = await store.getOurSenderKey(groupId);
    expect(rec2!.keyId, isNot(rec1.keyId));
  });

  test('create_group_partial_distribution_recipient_recorded_for_shrink',
      () async {
    final store = InMemorySenderKeyStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _SelectiveDirectChatRepo()..failRooms.add('direct_carol');
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-r4c';
    final rec1 = await e2ee.generateSenderKey(groupId, keyId: 1);
    expect((await store.getHolderLedger(groupId, rec1.keyId)).holders, isEmpty);

    final report = await ChatRepository.distributeAfterCreateGroup(
      distributionService: service,
      groupId: groupId,
      currentUserId: 'alice',
      activeMemberIds: const ['bob', 'carol'],
    );
    expect(report.hasAnyFailure, isTrue);
    expect(report.succeededMemberIds, ['bob']);
    expect(report.failedMemberIds, ['carol']);
    final ledger = await store.getHolderLedger(groupId, rec1.keyId);
    expect(ledger.sent, {'bob'});
    expect(ledger.holders, contains('bob'));

    // Pengeluaran bob memicu rekey meski awalnya tanpa penanda & distribusi parsial.
    repo.failRooms.clear();
    final rekeyed = await service.checkAndRekeyIfMembershipShrunk(
      groupId: groupId,
      currentUserId: 'alice',
      currentMemberIds: const ['alice', 'carol'],
    );
    expect(rekeyed, isTrue);
    final rec2 = await store.getOurSenderKey(groupId);
    expect(rec2!.keyId, isNot(rec1.keyId));
  });
}
