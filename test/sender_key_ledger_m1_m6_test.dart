import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/group_sender_key_models.dart';
import 'package:mekaar_chat/data/models/group_skdm_models.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FailableLedgerStore extends InMemorySenderKeyStore {
  bool failRead = false;
  final Set<String> failIntentFor = {};
  final Set<String> failConfirmFor = {};
  final List<String> events = [];

  @override
  Future<SenderKeyHolderLedger> getHolderLedger(
    String groupId,
    int keyId,
  ) async {
    events.add('read:$groupId:$keyId');
    if (failRead) {
      throw StateError('ledger_read_failed');
    }
    return super.getHolderLedger(groupId, keyId);
  }

  @override
  Future<void> recordDistributionIntent(
    String groupId,
    int keyId,
    Iterable<String> memberIds,
  ) async {
    final ids = memberIds.toList();
    events.add('intent:$groupId:$keyId:${ids.join(",")}');
    if (ids.any(failIntentFor.contains)) {
      throw StateError('ledger_intent_failed');
    }
    return super.recordDistributionIntent(groupId, keyId, ids);
  }

  @override
  Future<void> confirmDistributionSent(
    String groupId,
    int keyId,
    Iterable<String> memberIds,
  ) async {
    final ids = memberIds.toList();
    events.add('confirm:$groupId:$keyId:${ids.join(",")}');
    if (ids.any(failConfirmFor.contains)) {
      throw StateError('ledger_confirm_failed');
    }
    return super.confirmDistributionSent(groupId, keyId, ids);
  }
}

class _EventDirectChatRepo implements ChatRepository {
  final List<({String roomId, String content})> sentMessages = [];
  final Set<String> failRooms = {};
  final List<String>? events;

  _EventDirectChatRepo({this.events});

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
    events?.add('send:$roomId');
    if (failRooms.contains(roomId)) {
      throw StateError('send_failed:$roomId');
    }
    sentMessages.add((roomId: roomId, content: content));
    final now = DateTime.parse('2027-01-01T13:00:00Z');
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

Future<SenderKeyRecord> _makeLegacyCutoverKey(String groupId, int keyId) async {
  final ed = Ed25519();
  final kp = await ed.newKeyPairFromSeed(List<int>.filled(32, keyId % 250 + 1));
  final pub = await kp.extractPublicKey();
  final now = DateTime.parse('2027-01-01T13:00:00Z');
  return SenderKeyRecord(
    groupId: groupId,
    keyId: keyId,
    chainKey: List<int>.filled(32, 7),
    signingKeyPair: kp,
    signingPublicKeyBytes: pub.bytes,
    counter: 3,
    createdAt: now,
    updatedAt: now,
    ledgerCutoverRequired: true,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
  });

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  test('ledger_intent_write_failure_sends_no_skdm', () async {
    final store = _FailableLedgerStore()..failIntentFor.add('bob');
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo(events: store.events);
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-m1-intent';
    await e2ee.generateSenderKey(groupId, keyId: 1);

    final report = await service.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob', 'carol'],
    );
    expect(report.ledgerPersistFailed, isTrue);
    expect(report.hasAnyFailure, isTrue);
    expect(report.failedMemberIds, ['bob']);
    expect(report.succeededMemberIds, ['carol']);
    expect(repo.sentMessages.map((m) => m.roomId).toList(), ['direct_carol']);
    // Verifikasi intent carol ditulis SEBELUM send:direct_carol dan confirm sesudahnya.
    final intentIdx = store.events.indexOf('intent:$groupId:1:carol');
    final sendIdx = store.events.indexOf('send:direct_carol');
    final confirmIdx = store.events.indexOf('confirm:$groupId:1:carol');
    expect(intentIdx, greaterThanOrEqualTo(0));
    expect(sendIdx, greaterThan(intentIdx));
    expect(confirmIdx, greaterThan(sendIdx));
    expect(store.events, isNot(contains('send:direct_bob')));
  });

  test('ledger_read_failure_sends_no_skdm_and_report_fails', () async {
    final store = _FailableLedgerStore()..failRead = true;
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo(events: store.events);
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-m1-read';
    await e2ee.generateSenderKey(groupId, keyId: 1);

    final report = await service.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob', 'carol'],
    );
    expect(report.ledgerPersistFailed, isTrue);
    expect(report.hasAnyFailure, isTrue);
    expect(report.succeeded, 0);
    expect(report.failed, 2);
    expect(report.failedMemberIds, ['bob', 'carol']);
    expect(repo.sentMessages, isEmpty);
  });

  test('ledger_intent_holder_removed_triggers_rekey', () async {
    final store = _FailableLedgerStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo();
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-m2-intent';
    final rec1 = await e2ee.generateSenderKey(groupId, keyId: 1);
    // bob hanya berstate 'intent' (mis. gagal konfirmasi), carol 'sent'.
    await store.recordDistributionIntent(groupId, rec1.keyId, ['bob', 'carol']);
    await store.confirmDistributionSent(groupId, rec1.keyId, ['carol']);

    // bob dikeluarkan -> wajib terdeteksi shrink dan memicu rekey ke keyId baru.
    final rekeyed = await service.checkAndRekeyIfMembershipShrunk(
      groupId: groupId,
      currentUserId: 'alice',
      currentMemberIds: const ['alice', 'carol'],
    );
    expect(rekeyed, isTrue);
    final rec2 = await store.getOurSenderKey(groupId);
    expect(rec2!.keyId, isNot(rec1.keyId));
    expect((await store.getHolderLedger(groupId, rec2.keyId)).sent, {'carol'});
    expect(
      (await store.getHolderLedger(groupId, rec2.keyId)).holders,
      isNot(contains('bob')),
    );
  });

  test('ledger_confirm_failure_keeps_holder_and_retry_resends', () async {
    final store = _FailableLedgerStore()..failConfirmFor.add('bob');
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo();
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-m3-confirm';
    final rec = await e2ee.generateSenderKey(groupId, keyId: 1);

    final r1 = await service.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob'],
    );
    expect(r1.ledgerPersistFailed, isTrue);
    expect(r1.hasAnyFailure, isTrue);
    expect(r1.succeededMemberIds, isEmpty);
    expect(repo.sentMessages.length, 1);
    final ledger1 = await store.getHolderLedger(groupId, rec.keyId);
    expect(ledger1.holders, contains('bob'));
    expect(ledger1.sent, isNot(contains('bob')));

    // Retry berikutnya mengirim ulang bob (idempoten) dan menaikkan ke sent.
    store.failConfirmFor.clear();
    final r2 = await service.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob'],
    );
    expect(r2.allSucceeded, isTrue);
    expect(r2.succeededMemberIds, ['bob']);
    expect(repo.sentMessages.length, 2);
    final ledger2 = await store.getHolderLedger(groupId, rec.keyId);
    expect(ledger2.sent, contains('bob'));
  });

  test('ledger_fallback_aggregator_never_terminal_on_ledger_failure', () async {
    final agg = await ChatRepository.aggregateSharedGroupSkdmReports(
      groupIds: const ['g1', 'g2'],
      requesterId: 'bob',
      distributeForGroup: (gid) async {
        if (gid == 'g1') {
          return const SkdmDistributionReport(
            attempted: 1,
            succeeded: 1,
            failed: 0,
            succeededMemberIds: ['bob'],
            identityPublished: true,
            ledgerPersistFailed: false,
          );
        }
        return const SkdmDistributionReport(
          attempted: 1,
          succeeded: 0,
          failed: 1,
          failedMemberIds: ['bob'],
          identityPublished: false,
          ledgerPersistFailed: true,
        );
      },
    );
    expect(agg.sharedGroupCount, 2);
    expect(agg.report.succeeded, 1);
    expect(agg.report.failed, 1);
    expect(agg.report.succeededMemberIds, ['bob']);
    expect(agg.report.failedMemberIds, ['bob']);
    expect(agg.report.identityPublished, isFalse);
    expect(agg.report.ledgerPersistFailed, isTrue);
    expect(agg.report.hasAnyFailure, isTrue);
    expect(agg.report.allSucceeded, isFalse);

    // Pastikan cabang exception juga menggagalkan seluruh agregasi secara jujur.
    final aggThrow = await ChatRepository.aggregateSharedGroupSkdmReports(
      groupIds: const ['g1', 'g2'],
      requesterId: 'bob',
      distributeForGroup: (gid) async {
        if (gid == 'g1') {
          return const SkdmDistributionReport(
            attempted: 1,
            succeeded: 1,
            failed: 0,
            succeededMemberIds: ['bob'],
          );
        }
        throw StateError('boom');
      },
    );
    expect(aggThrow.report.identityPublished, isFalse);
    expect(aggThrow.report.ledgerPersistFailed, isTrue);
    expect(aggThrow.report.hasAnyFailure, isTrue);
  });

  test('ledger_sent_skipped_intent_resent_force_resend_keeps_sent', () async {
    final store = _FailableLedgerStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo();
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-m3-states';
    final rec = await e2ee.generateSenderKey(groupId, keyId: 1);
    await store.recordDistributionIntent(groupId, rec.keyId, ['bob', 'carol']);
    await store.confirmDistributionSent(groupId, rec.keyId, ['bob']);

    // Distribusi biasa: bob (sent) dilewati, carol (intent) dikirim ulang & dikonfirmasi.
    final normal = await service.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob', 'carol'],
    );
    expect(normal.allSucceeded, isTrue);
    expect(repo.sentMessages.map((m) => m.roomId).toList(), ['direct_carol']);

    // forceResend saat kirim gagal untuk bob TIDAK boleh menurunkan state 'sent' bob ke 'intent'.
    repo.failRooms.add('direct_bob');
    final forced = await service.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob'],
      forceResend: true,
    );
    expect(forced.hasAnyFailure, isTrue);
    final ledger = await store.getHolderLedger(groupId, rec.keyId);
    expect(ledger.sent, contains('bob'));
  });

  test('ledger_partial_distribution_removed_recipient_rekeys', () async {
    final store = _FailableLedgerStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo()..failRooms.add('direct_carol');
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-m2-partial';
    final rec1 = await e2ee.generateSenderKey(groupId, keyId: 1);
    final report = await service.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob', 'carol'],
    );
    expect(report.hasAnyFailure, isTrue);
    expect(report.succeededMemberIds, ['bob']);
    // bob sent, carol intent (karena gagal sesudah intent).
    final ledger1 = await store.getHolderLedger(groupId, rec1.keyId);
    expect(ledger1.sent, {'bob'});
    expect(ledger1.holders, containsAll(['bob', 'carol']));

    // bob dikeluarkan -> rekey!
    repo.failRooms.clear();
    final rekeyed = await service.checkAndRekeyIfMembershipShrunk(
      groupId: groupId,
      currentUserId: 'alice',
      currentMemberIds: const ['alice', 'carol'],
    );
    expect(rekeyed, isTrue);
    expect((await store.getOurSenderKey(groupId))!.keyId, isNot(rec1.keyId));
  });

  test('ledger_auto_reply_uses_detailed_intent_path', () async {
    final store = _FailableLedgerStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo(events: store.events);
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-m6-autoreply';
    final req = SenderKeyRequest(
      groupId: groupId,
      requesterId: 'bob',
      targetSenderId: 'alice',
      keyId: 1,
      requestedAt: DateTime.parse('2027-01-01T13:00:00Z'),
    );
    final raw = jsonEncode({
      'type': GroupKeyDistributionService.controlTypeSkRequest,
      'payload': req.toJson(),
    });

    final res = await service.handleIncomingSystemControlMessageDetailed(
      senderId: 'bob',
      currentUserId: 'alice',
      rawContent: raw,
    );
    expect(res.outcome, SystemControlProcessOutcome.processed);
    final rec = await store.getOurSenderKey(groupId);
    final intentIdx = store.events.indexOf('intent:$groupId:${rec!.keyId}:bob');
    final sendIdx = store.events.indexOf('send:direct_bob');
    final confirmIdx = store.events.indexOf('confirm:$groupId:${rec.keyId}:bob');
    expect(intentIdx, greaterThanOrEqualTo(0));
    expect(sendIdx, greaterThan(intentIdx));
    expect(confirmIdx, greaterThan(sendIdx));
    expect((await store.getHolderLedger(groupId, rec.keyId)).sent, {'bob'});

    // Bila tulis intent gagal -> auto-reply transientFailure dan 0 kirim.
    store.events.clear();
    store.failIntentFor.add('carol');
    final reqCarol = SenderKeyRequest(
      groupId: groupId,
      requesterId: 'carol',
      targetSenderId: 'alice',
      keyId: rec.keyId,
      requestedAt: DateTime.parse('2027-01-01T13:00:00Z'),
    );
    final resFail = await service.handleIncomingSystemControlMessageDetailed(
      senderId: 'carol',
      currentUserId: 'alice',
      rawContent: jsonEncode({
        'type': GroupKeyDistributionService.controlTypeSkRequest,
        'payload': reqCarol.toJson(),
      }),
    );
    expect(resFail.outcome, SystemControlProcessOutcome.transientFailure);
    expect(store.events, isNot(contains('send:direct_carol')));
  });

  test('ledger_legacy_key_rotates_before_distribution_and_encrypt', () async {
    final store = _FailableLedgerStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo();
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-m4-legacy';
    final legacyKey = await _makeLegacyCutoverKey(groupId, 7);
    await store.saveOurSenderKey(legacyKey);
    await store.recordDistributionIntent(groupId, 7, ['ex_member']);
    await store.confirmDistributionSent(groupId, 7, ['ex_member']);

    // Enkripsi langsung dengan kunci cutover WAJIB melempar sebelum ratchet.
    await expectLater(
      e2ee.encryptGroupMessage(
        groupId: groupId,
        senderId: 'alice',
        plaintext: 'rahasia',
      ),
      throwsA(isA<StateError>()),
    );

    // Distribusi otomatis merotasi ke keyId baru, membuang ledger lama, tidak kirim ke ex_member.
    final report = await service.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob'],
    );
    expect(report.allSucceeded, isTrue);
    final rotated = await store.getOurSenderKey(groupId);
    expect(rotated!.keyId, isNot(7));
    expect(rotated.ledgerCutoverRequired, isFalse);
    expect((await store.getHolderLedger(groupId, 7)).holders, isEmpty);
    expect(repo.sentMessages.map((m) => m.roomId).toList(), ['direct_bob']);

    // Enkripsi sesudah cutover berhasil dengan keyId baru.
    final env = await e2ee.encryptGroupMessage(
      groupId: groupId,
      senderId: 'alice',
      plaintext: 'rahasia-baru',
    );
    expect(env.keyId, rotated.keyId);
  });

  test('ledger_legacy_edit_reencrypt_ensures_distribution_first', () async {
    final store = _FailableLedgerStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo();
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-m4-edit';
    await store.saveOurSenderKey(await _makeLegacyCutoverKey(groupId, 11));

    // Edit tanpa ensure-distribusi gagal (kunci cutover).
    await expectLater(
      e2ee.encryptGroupMessage(
        groupId: groupId,
        senderId: 'alice',
        plaintext: 'edit-1',
      ),
      throwsA(isA<StateError>()),
    );

    // Jalur edit produksi memanggil ensure-distribusi dulu -> rotasi & enkripsi berhasil.
    await ChatRepository.ensureSenderKeyDistributedBeforeEncrypt(
      roomId: groupId,
      currentUserId: 'alice',
      store: store,
      fetchActiveMemberIds: () async => const ['alice', 'bob'],
      distributeToMembers: (peers) =>
          ChatRepository.distributeOrThrowForGroupSend(
        distributionService: service,
        roomId: groupId,
        currentUserId: 'alice',
        memberIds: peers,
      ),
    );
    final env = await e2ee.encryptGroupMessage(
      groupId: groupId,
      senderId: 'alice',
      plaintext: 'edit-1',
    );
    expect(env.keyId, isNot(11));
    expect(repo.sentMessages.map((m) => m.roomId).toList(), ['direct_bob']);
  });

  test('ledger_migration_v13_drops_tracker_marks_cutover', () async {
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(version: 1),
    );
    addTearDown(db.close);

    // Simulasikan skema v12 lengkap dengan kunci lama, baris ledger lama, dan tabel tracker lama.
    await db.execute('''
      CREATE TABLE group_sender_keys (
        group_id TEXT PRIMARY KEY,
        key_id INTEGER NOT NULL,
        chain_key TEXT NOT NULL,
        signing_seed TEXT NOT NULL,
        signing_pub_key TEXT NOT NULL,
        counter INTEGER NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.insert('group_sender_keys', {
      'group_id': 'g-v12',
      'key_id': 5,
      'chain_key': base64Encode(List<int>.filled(32, 1)),
      'signing_seed': base64Encode(List<int>.filled(32, 2)),
      'signing_pub_key': base64Encode(List<int>.filled(32, 3)),
      'counter': 9,
      'created_at': '2026-12-01T00:00:00Z',
      'updated_at': '2026-12-01T00:00:00Z',
    });
    await db.execute('''
      CREATE TABLE group_membership_tracker (
        group_id TEXT PRIMARY KEY,
        member_ids TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE group_skdm_distributed (
        group_id TEXT NOT NULL,
        key_id INTEGER NOT NULL,
        member_id TEXT NOT NULL,
        distributed_at TEXT NOT NULL,
        PRIMARY KEY (group_id, key_id, member_id)
      )
    ''');
    await db.insert('group_skdm_distributed', {
      'group_id': 'g-v12',
      'key_id': 5,
      'member_id': 'bob',
      'distributed_at': '2026-12-01T00:00:00Z',
    });

    await db.transaction((txn) async {
      await LocalMessageDatabase.migrateToLedgerV13(txn);
    });

    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    );
    expect(
      tables.map((r) => r['name']).toList(),
      isNot(contains('group_membership_tracker')),
    );
    final keyRows = await db.query('group_sender_keys');
    expect(keyRows.single['ledger_cutover_required'], 1);
    final ledgerRows = await db.query('group_skdm_distributed');
    expect(ledgerRows.single['delivery_state'], 'sent');
  });

  test('ledger_new_key_prunes_old_key_rows', () async {
    final store = InMemorySenderKeyStore();
    final e2ee = GroupE2eeService(store: store);
    const groupId = 'grp-m5-prune';

    final k1 = await e2ee.generateSenderKey(groupId, keyId: 1);
    await store.recordDistributionIntent(groupId, k1.keyId, ['bob']);
    await store.confirmDistributionSent(groupId, k1.keyId, ['bob']);
    expect((await store.getHolderLedger(groupId, 1)).holders, {'bob'});

    // Generate keyId baru membuang baris ledger keyId lama secara atomik.
    final k2 = await e2ee.generateSenderKey(groupId, keyId: 2);
    expect((await store.getHolderLedger(groupId, 1)).holders, isEmpty);

    // Bahkan bila keyId=1 dipakai ulang kelak, pemegang lama tidak hidup kembali.
    await e2ee.generateSenderKey(groupId, keyId: 1);
    expect((await store.getHolderLedger(groupId, k2.keyId)).holders, isEmpty);
    expect((await store.getHolderLedger(groupId, 1)).holders, isEmpty);
  });

  test('ledger_empty_membership_fetch_does_not_rotate_or_encrypt', () async {
    final store = _FailableLedgerStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo();
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-m2-empty';
    final rec = await e2ee.generateSenderKey(groupId, keyId: 1);
    await store.recordDistributionIntent(groupId, rec.keyId, ['bob']);
    await store.confirmDistributionSent(groupId, rec.keyId, ['bob']);

    // checkAndRekeyIfMembershipShrunk dengan daftar kosong -> tidak clear, tidak rotasi, false.
    final shrunk = await service.checkAndRekeyIfMembershipShrunk(
      groupId: groupId,
      currentUserId: 'alice',
      currentMemberIds: const [],
    );
    expect(shrunk, isFalse);
    expect((await store.getOurSenderKey(groupId))!.keyId, 1);
    expect((await store.getHolderLedger(groupId, 1)).sent, {'bob'});
    expect(repo.sentMessages, isEmpty);

    // ensureSenderKeyDistributedBeforeEncrypt dengan fetch kosong -> throw sebelum distribusi/enkripsi.
    var distributed = 0;
    var encrypted = 0;
    await expectLater(
      () async {
        await ChatRepository.ensureSenderKeyDistributedBeforeEncrypt(
          roomId: groupId,
          currentUserId: 'alice',
          store: store,
          fetchActiveMemberIds: () async => const [],
          distributeToMembers: (_) async {
            distributed++;
          },
        );
        encrypted++;
      }(),
      throwsA(isA<StateError>()),
    );
    expect(distributed, 0);
    expect(encrypted, 0);
  });
}
