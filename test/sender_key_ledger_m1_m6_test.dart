import 'dart:async';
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
  bool failStrictRead = false;
  final Set<String> failIntentFor = {};
  final Set<String> failConfirmFor = {};
  final List<String> events = [];
  int casSaveAttempts = 0;
  int casSaveWins = 0;
  Future<void> Function(String groupId, SenderKeyRecord? snap)? onStrictRead;
  Future<void> Function(
    SenderKeyRecord? expected,
    SenderKeyRecord next,
    bool exactSnapshot,
  )? onBeforeCasSave;
  Future<void> Function(String groupId, int keyId, SenderKeyHolderLedger snap)?
      onAfterLedgerRead;

  @override
  Future<SenderKeyRecord?> getOurSenderKeyStrict(String groupId) async {
    events.add('strict_read:$groupId');
    if (failStrictRead) {
      throw StateError('strict_read_failed');
    }
    final snap = await super.getOurSenderKeyStrict(groupId);
    if (onStrictRead != null) {
      await onStrictRead!(groupId, snap);
    }
    return snap;
  }

  @override
  Future<bool> trySaveOurSenderKeyCas({
    required SenderKeyRecord? expected,
    required SenderKeyRecord next,
    bool exactSnapshot = false,
  }) async {
    casSaveAttempts++;
    events.add('cas_attempt:${next.groupId}:${next.keyId}');
    if (onBeforeCasSave != null) {
      await onBeforeCasSave!(expected, next, exactSnapshot);
    }
    final won = await super.trySaveOurSenderKeyCas(
      expected: expected,
      next: next,
      exactSnapshot: exactSnapshot,
    );
    if (won) {
      casSaveWins++;
      events.add('cas_won:${next.groupId}:${next.keyId}');
    } else {
      events.add('cas_lost:${next.groupId}:${next.keyId}');
    }
    return won;
  }

  @override
  Future<SenderKeyHolderLedger> getHolderLedger(
    String groupId,
    int keyId,
  ) async {
    events.add('read:$groupId:$keyId');
    if (failRead) {
      throw StateError('ledger_read_failed');
    }
    final snap = await super.getHolderLedger(groupId, keyId);
    if (onAfterLedgerRead != null) {
      await onAfterLedgerRead!(groupId, keyId, snap);
    }
    return snap;
  }

  @override
  Future<void> recordDistributionIntent(
    String groupId,
    int keyId,
    Iterable<String> memberIds, {
    required List<int> expectedSigningPublicKeyBytes,
  }) async {
    final ids = memberIds.toList();
    events.add('intent:$groupId:$keyId:${ids.join(",")}');
    if (ids.any(failIntentFor.contains)) {
      throw StateError('ledger_intent_failed');
    }
    return super.recordDistributionIntent(
      groupId,
      keyId,
      ids,
      expectedSigningPublicKeyBytes: expectedSigningPublicKeyBytes,
    );
  }

  @override
  Future<void> confirmDistributionSent(
    String groupId,
    int keyId,
    Iterable<String> memberIds, {
    required List<int> expectedSigningPublicKeyBytes,
  }) async {
    final ids = memberIds.toList();
    events.add('confirm:$groupId:$keyId:${ids.join(",")}');
    if (ids.any(failConfirmFor.contains)) {
      throw StateError('ledger_confirm_failed');
    }
    return super.confirmDistributionSent(
      groupId,
      keyId,
      ids,
      expectedSigningPublicKeyBytes: expectedSigningPublicKeyBytes,
    );
  }
}

class _EventDirectChatRepo implements ChatRepository {
  final List<({String roomId, String content})> sentMessages = [];
  final Set<String> failRooms = {};
  final List<String>? events;
  Future<void> Function(String roomId, String content)? onBeforeSend;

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
    if (onBeforeSend != null) {
      await onBeforeSend!(roomId, content);
    }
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
    await store.recordDistributionIntent(
      groupId,
      rec1.keyId,
      ['bob', 'carol'],
      expectedSigningPublicKeyBytes: rec1.signingPublicKeyBytes,
    );
    await store.confirmDistributionSent(
      groupId,
      rec1.keyId,
      ['carol'],
      expectedSigningPublicKeyBytes: rec1.signingPublicKeyBytes,
    );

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
    await store.recordDistributionIntent(
      groupId,
      rec.keyId,
      ['bob', 'carol'],
      expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes,
    );
    await store.confirmDistributionSent(
      groupId,
      rec.keyId,
      ['bob'],
      expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes,
    );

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
    // C17: auto-reply hanya untuk keyId yang masih dimiliki; record harus ada.
    await e2ee.generateSenderKey(groupId, keyId: 1);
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
    await store.recordDistributionIntent(
      groupId,
      7,
      ['ex_member'],
      expectedSigningPublicKeyBytes: legacyKey.signingPublicKeyBytes,
    );
    await store.confirmDistributionSent(
      groupId,
      7,
      ['ex_member'],
      expectedSigningPublicKeyBytes: legacyKey.signingPublicKeyBytes,
    );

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
    await store.recordDistributionIntent(
      groupId,
      k1.keyId,
      ['bob'],
      expectedSigningPublicKeyBytes: k1.signingPublicKeyBytes,
    );
    await store.confirmDistributionSent(
      groupId,
      k1.keyId,
      ['bob'],
      expectedSigningPublicKeyBytes: k1.signingPublicKeyBytes,
    );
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

  // ── Putaran 2: Kontrak Beku C1–C5 (10 Tes Interleaving) ───────────────

  SenderKeyDistributionMessage decodeSkdmPayload(String rawContent) {
    final decoded = jsonDecode(rawContent) as Map<String, dynamic>;
    return SenderKeyDistributionMessage.tryParse(decoded['payload'])!;
  }

  test('ledger_concurrent_cutover_detailed_twice_generates_single_key',
      () async {
    final store = _FailableLedgerStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo(events: store.events);
    final s1 = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;
    final s2 = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-c1-cutover-twice';
    await store.saveOurSenderKey(await _makeLegacyCutoverKey(groupId, 7));

    final f1 = s1.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob'],
    );
    final f2 = s2.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob'],
    );
    final results = await Future.wait([f1, f2]);
    expect(results[0].allSucceeded, isTrue);
    expect(results[1].allSucceeded, isTrue);
    expect(store.casSaveWins, 1);

    final finalRec = (await store.getOurSenderKeyStrict(groupId))!;
    expect(finalRec.keyId, isNot(7));
    expect(finalRec.ledgerCutoverRequired, isFalse);
    expect(repo.sentMessages.length, 1);
    final skdm = decodeSkdmPayload(repo.sentMessages.single.content);
    expect(skdm.keyId, finalRec.keyId);
    expect(skdm.signingPublicKeyBytes, finalRec.signingPublicKeyBytes);
    expect((await store.getHolderLedger(groupId, finalRec.keyId)).sent, {'bob'});
    expect((await store.getHolderLedger(groupId, 7)).holders, isEmpty);
  });

  test('ledger_concurrent_cutover_shrink_vs_detailed_single_rotation',
      () async {
    final store = _FailableLedgerStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo(events: store.events);
    final sShrink = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;
    final sDetailed = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-c1-shrink-vs-detailed';
    await store.saveOurSenderKey(await _makeLegacyCutoverKey(groupId, 7));

    final shrinkReadEntered = Completer<void>();
    final shrinkRelease = Completer<void>();
    var heldOnce = false;
    store.onStrictRead = (gid, snap) async {
      if (!heldOnce && gid == groupId && (snap?.ledgerCutoverRequired ?? false)) {
        heldOnce = true;
        shrinkReadEntered.complete();
        await shrinkRelease.future;
      }
    };

    final shrinkFuture = sShrink.checkAndRekeyIfMembershipShrunk(
      groupId: groupId,
      currentUserId: 'alice',
      currentMemberIds: const ['alice', 'bob'],
    );
    await shrinkReadEntered.future;

    // detailed mencoba jalan saat shrink memegang lock -> antre hingga shrink dilepas.
    final detailedFuture = sDetailed.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob'],
    );
    shrinkRelease.complete();

    final shrinkOk = await shrinkFuture;
    final detailedRep = await detailedFuture;
    expect(shrinkOk, isTrue);
    expect(detailedRep.allSucceeded, isTrue);
    expect(store.casSaveWins, 1);

    final finalRec = (await store.getOurSenderKeyStrict(groupId))!;
    expect(repo.sentMessages.length, 1);
    final skdm = decodeSkdmPayload(repo.sentMessages.single.content);
    expect(skdm.keyId, finalRec.keyId);
    expect(skdm.signingPublicKeyBytes, finalRec.signingPublicKeyBytes);
  });

  test('ledger_detailed_inflight_vs_shrink_no_skdm_to_removed_after_shrink',
      () async {
    final store = _FailableLedgerStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo(events: store.events);
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-c2-inflight-shrink';
    final rec1 = await e2ee.generateSenderKey(groupId, keyId: 1);
    await store.recordDistributionIntent(
      groupId,
      rec1.keyId,
      ['bob', 'carol'],
      expectedSigningPublicKeyBytes: rec1.signingPublicKeyBytes,
    );
    await store.confirmDistributionSent(
      groupId,
      rec1.keyId,
      ['bob', 'carol'],
      expectedSigningPublicKeyBytes: rec1.signingPublicKeyBytes,
    );

    final sendEntered = Completer<void>();
    final sendRelease = Completer<void>();
    repo.onBeforeSend = (roomId, _) async {
      if (roomId == 'direct_carol' && !sendEntered.isCompleted) {
        sendEntered.complete();
        await sendRelease.future;
      }
    };

    // Detailed forceResend dimulai ke [bob, carol], ditahan di kirim ke carol.
    final detailedFuture = service.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'carol', 'bob'],
      forceResend: true,
    );
    await sendEntered.future;

    // Shrink (carol dikeluarkan) antre di belakang detailed karena serialisasi grup.
    final shrinkFuture = service.checkAndRekeyIfMembershipShrunk(
      groupId: groupId,
      currentUserId: 'alice',
      currentMemberIds: const ['alice', 'bob'],
    );
    sendRelease.complete();

    final dRep = await detailedFuture;
    final shrunk = await shrinkFuture;
    expect(dRep.allSucceeded, isTrue);
    expect(shrunk, isTrue);

    final rec2 = (await store.getOurSenderKeyStrict(groupId))!;
    expect(rec2.keyId, isNot(rec1.keyId));
    // Ledger lama kosong dan tidak hidup kembali.
    expect((await store.getHolderLedger(groupId, rec1.keyId)).holders, isEmpty);
    // SKDM terakhir ke carol hanya keyId 1 (SEBELUM shrink); tidak ada keyId 2 ke carol.
    final carolSkdms = repo.sentMessages
        .where((m) => m.roomId == 'direct_carol')
        .map((m) => decodeSkdmPayload(m.content))
        .toList();
    expect(carolSkdms.every((s) => s.keyId == rec1.keyId), isTrue);
    final bobFinalSkdm = repo.sentMessages
        .where((m) => m.roomId == 'direct_bob')
        .map((m) => decodeSkdmPayload(m.content))
        .last;
    expect(bobFinalSkdm.keyId, rec2.keyId);
    expect(bobFinalSkdm.signingPublicKeyBytes, rec2.signingPublicKeyBytes);
  });

  test('ledger_rotation_vs_detailed_stale_ledger_read_no_old_key_resend',
      () async {
    final store = _FailableLedgerStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo(events: store.events);
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-c2-stale-ledger';
    final rec1 = await e2ee.generateSenderKey(groupId, keyId: 1);

    // Simulasikan rotasi langsung di store tepat sesudah detailed membaca ledger keyId 1.
    final readEntered = Completer<void>();
    final readRelease = Completer<void>();
    var held = false;
    store.onAfterLedgerRead = (gid, keyId, _) async {
      if (!held && gid == groupId && keyId == rec1.keyId) {
        held = true;
        readEntered.complete();
        await readRelease.future;
      }
    };

    final detailedFuture = service.distributeSenderKeyToGroupMembersDetailed(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob', 'carol'],
    );
    await readEntered.future;

    // Pihak eksternal menyelesaikan rotasi CAS ke keyId baru.
    final rotRes = await e2ee.rotateOurSenderKeyCas(groupId, expected: rec1);
    expect(rotRes.won, isTrue);
    readRelease.complete();

    final report = await detailedFuture;
    // C14/R5: epoch basi mendistribusikan record pemenang, bukan gagal permanen.
    expect(report.staleEpoch, isTrue);
    expect(report.allSucceeded, isTrue);
    expect(report.succeededMemberIds, containsAll(['bob', 'carol']));
    // Tidak ada SKDM kunci lama; semua SKDM adalah record pemenang.
    expect(repo.sentMessages, hasLength(2));
    for (final m in repo.sentMessages) {
      final skdm = decodeSkdmPayload(m.content);
      expect(skdm.keyId, rotRes.record.keyId);
      expect(skdm.signingPublicKeyBytes, rotRes.record.signingPublicKeyBytes);
    }
    expect((await store.getHolderLedger(groupId, rec1.keyId)).holders, isEmpty);
    expect(
      (await store.getHolderLedger(groupId, rotRes.record.keyId)).sent,
      {'bob', 'carol'},
    );
  });

  test('ledger_encrypt_vs_rotation_no_envelope_before_distribution', () async {
    final store = _FailableLedgerStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo(events: store.events);
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    const groupId = 'grp-c4-enc-vs-rot';
    await e2ee.generateSenderKey(groupId, keyId: 1);

    final rotSendEntered = Completer<void>();
    final rotSendRelease = Completer<void>();
    repo.onBeforeSend = (roomId, _) async {
      if (roomId == 'direct_bob' && !rotSendEntered.isCompleted) {
        rotSendEntered.complete();
        await rotSendRelease.future;
      }
    };

    final rotFuture = service.rotateAndDistributeSenderKey(
      groupId: groupId,
      currentUserId: 'alice',
      memberUserIds: const ['alice', 'bob'],
    );
    await rotSendEntered.future;

    // Kirim grup komposit ensure+encrypt dimulai saat rotasi ditahan sebelum SKDM terkirim.
    GroupMessageEnvelope? envelope;
    final sendOrderFuture = service.runSenderKeyGroupSerialized(
      groupId,
      () async {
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
        store.events.add('encrypt_enter');
        envelope = await e2ee.encryptGroupMessage(
          groupId: groupId,
          senderId: 'alice',
          plaintext: 'halo-sesudah-rotasi',
        );
      },
    );

    // Envelope belum boleh terbentuk sebelum SKDM rotasi selesai terkirim.
    expect(envelope, isNull);
    rotSendRelease.complete();

    final rotatedRec = await rotFuture;
    await sendOrderFuture;

    expect(envelope, isNotNull);
    expect(envelope!.keyId, rotatedRec.keyId);
    expect(envelope!.counter, 0);
    final sendIdx = store.events.indexOf('send:direct_bob');
    final encIdx = store.events.indexOf('encrypt_enter');
    expect(sendIdx, greaterThanOrEqualTo(0));
    expect(encIdx, greaterThan(sendIdx));
  });

  test('ledger_cas_rotation_loser_never_distributes_candidate', () async {
    final store = _FailableLedgerStore();
    final e2eeA = GroupE2eeService(store: store);
    final e2eeB = GroupE2eeService(store: store);

    const groupId = 'grp-c1-cas-loser';
    final initial = await e2eeA.generateSenderKey(groupId, keyId: 1);

    final gateEntered = Completer<void>();
    final gateRelease = Completer<void>();
    var firstCasHeld = false;
    store.onBeforeCasSave = (expected, next, _) async {
      if (!firstCasHeld && next.groupId == groupId) {
        firstCasHeld = true;
        gateEntered.complete();
        await gateRelease.future;
      }
    };

    // Dua rotasi CAS konkuren dari snapshot yang sama via dua instance service berbeda.
    final rotAFuture = e2eeA.rotateOurSenderKeyCas(groupId, expected: initial);
    await gateEntered.future;
    final rotBFuture = e2eeB.rotateOurSenderKeyCas(groupId, expected: initial);
    gateRelease.complete();

    final resA = await rotAFuture;
    final resB = await rotBFuture;
    final winner = resA.won ? resA : resB;
    final loser = resA.won ? resB : resA;

    expect(resA.won != resB.won, isTrue);
    expect(loser.won, isFalse);
    // Pemenang dan yang kalah mengembalikan identitas materi pemenang yang sama.
    expect(loser.record.keyId, winner.record.keyId);
    expect(
      loser.record.signingPublicKeyBytes,
      winner.record.signingPublicKeyBytes,
    );
    final stored = (await store.getOurSenderKeyStrict(groupId))!;
    expect(stored.signingPublicKeyBytes, winner.record.signingPublicKeyBytes);
  });

  test('ledger_intent_confirm_stale_epoch_rejected_no_ledger_resurrection',
      () async {
    // 1. InMemorySenderKeyStore
    final memStore = InMemorySenderKeyStore();
    final memE2ee = GroupE2eeService(store: memStore);
    const gidMem = 'grp-c2-mem';
    final oldMem = await memE2ee.generateSenderKey(gidMem, keyId: 1);
    await memStore.recordDistributionIntent(
      gidMem,
      oldMem.keyId,
      ['bob'],
      expectedSigningPublicKeyBytes: oldMem.signingPublicKeyBytes,
    );
    final rotMem = await memE2ee.rotateOurSenderKeyCas(gidMem, expected: oldMem);
    expect(rotMem.won, isTrue);

    await expectLater(
      memStore.recordDistributionIntent(
        gidMem,
        oldMem.keyId,
        ['carol'],
        expectedSigningPublicKeyBytes: oldMem.signingPublicKeyBytes,
      ),
      throwsA(isA<SenderKeyStaleEpochException>()),
    );
    await expectLater(
      memStore.confirmDistributionSent(
        gidMem,
        oldMem.keyId,
        ['bob'],
        expectedSigningPublicKeyBytes: oldMem.signingPublicKeyBytes,
      ),
      throwsA(isA<SenderKeyStaleEpochException>()),
    );
    expect((await memStore.getHolderLedger(gidMem, oldMem.keyId)).holders, isEmpty);

    // 2. SqlCipherSenderKeyStore pada SQLite FFI nyata
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (d, _) async {
          await LocalMessageDatabase.migrateToLedgerV13(d);
          await d.execute('''
            CREATE TABLE IF NOT EXISTS group_sender_keys (
              group_id TEXT PRIMARY KEY,
              key_id INTEGER NOT NULL,
              chain_key TEXT NOT NULL,
              signing_seed TEXT NOT NULL,
              signing_pub_key TEXT NOT NULL,
              counter INTEGER NOT NULL,
              created_at TEXT NOT NULL,
              updated_at TEXT NOT NULL,
              ledger_cutover_required INTEGER NOT NULL DEFAULT 0
            )
          ''');
        },
      ),
    );
    LocalMessageDatabase.instance.setDatabaseForTest(db);
    addTearDown(() async {
      LocalMessageDatabase.instance.setDatabaseForTest(null);
      await db.close();
    });

    final sqlStore = SqlCipherSenderKeyStore.instance;
    final sqlE2ee = GroupE2eeService(store: sqlStore);
    const gidSql = 'grp-c2-sql';
    final oldSql = await sqlE2ee.generateSenderKey(gidSql, keyId: 1);
    await sqlStore.recordDistributionIntent(
      gidSql,
      oldSql.keyId,
      ['bob'],
      expectedSigningPublicKeyBytes: oldSql.signingPublicKeyBytes,
    );
    final rotSql = await sqlE2ee.rotateOurSenderKeyCas(gidSql, expected: oldSql);
    expect(rotSql.won, isTrue);

    await expectLater(
      sqlStore.recordDistributionIntent(
        gidSql,
        oldSql.keyId,
        ['carol'],
        expectedSigningPublicKeyBytes: oldSql.signingPublicKeyBytes,
      ),
      throwsA(isA<SenderKeyStaleEpochException>()),
    );
    await expectLater(
      sqlStore.confirmDistributionSent(
        gidSql,
        oldSql.keyId,
        ['bob'],
        expectedSigningPublicKeyBytes: oldSql.signingPublicKeyBytes,
      ),
      throwsA(isA<SenderKeyStaleEpochException>()),
    );
    expect((await sqlStore.getHolderLedger(gidSql, oldSql.keyId)).holders, isEmpty);
  });

  test(
      'ledger_group_serialization_nested_no_deadlock_and_escaped_callback_queues',
      () async {
    final store = _FailableLedgerStore();
    final e2ee = GroupE2eeService(store: store);
    final repo = _EventDirectChatRepo(events: store.events);
    final service = GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: e2ee,
      chatRepository: repo,
      membershipVerifier: (_, _, _) async => true,
    )..identityKeyPublisherOverrideForTest = (_, _) async => true;

    // 1. Nested awaited shrink -> detailed tidak deadlock.
    await e2ee.generateSenderKey('grp-a', keyId: 1);
    await service.checkAndRekeyIfMembershipShrunk(
      groupId: 'grp-a',
      currentUserId: 'alice',
      currentMemberIds: const ['alice', 'bob'],
    ).timeout(const Duration(seconds: 2));

    // 2. Grup lain ('grp-b') tidak terblokir gate grup pertama ('grp-a').
    final aEntered = Completer<void>();
    final aRelease = Completer<void>();
    final bDone = Completer<void>();
    final events = <String>[];

    final lockA = service.runSenderKeyGroupSerialized('grp-a', () async {
      events.add('a_start');
      aEntered.complete();
      await aRelease.future;
      events.add('a_end');
    });
    await aEntered.future;
    await service.runSenderKeyGroupSerialized('grp-b', () async {
      events.add('b_ran_while_a_held');
      bDone.complete();
    });
    await bDone.future;
    aRelease.complete();
    await lockA;
    expect(events, ['a_start', 'b_ran_while_a_held', 'a_end']);

    // 3. Callback Timer yang lolos dari Zone lock antre di belakang pemegang baru.
    final seq = <String>[];
    final secondEntered = Completer<void>();
    final secondRelease = Completer<void>();
    final escapedDone = Completer<void>();
    Timer? escapedTimer;

    await service.runSenderKeyGroupSerialized('grp-z', () async {
      seq.add('first');
      escapedTimer = Timer(const Duration(milliseconds: 20), () {
        unawaited(
          service
              .runSenderKeyGroupSerialized('grp-z', () async {
                seq.add('escaped');
              })
              .then((_) => escapedDone.complete()),
        );
      });
    });

    final secondFuture = service.runSenderKeyGroupSerialized('grp-z', () async {
      seq.add('second_start');
      secondEntered.complete();
      await secondRelease.future;
      seq.add('second_end');
    });
    await secondEntered.future;
    secondRelease.complete();
    await Future.wait([secondFuture, escapedDone.future]);
    escapedTimer?.cancel();
    expect(seq, ['first', 'second_start', 'second_end', 'escaped']);
  });

  test('ledger_concurrent_first_generate_single_material', () async {
    final store = _FailableLedgerStore();
    final e2eeA = GroupE2eeService(store: store);
    final e2eeB = GroupE2eeService(store: store);

    const groupId = 'grp-c5-first';
    // Error baca strict wajib melempar, bukan dianggap absen & generate menimpa.
    store.failStrictRead = true;
    await expectLater(
      e2eeA.getOrGenerateOurSenderKey(groupId),
      throwsA(isA<StateError>()),
    );
    expect(store.casSaveAttempts, 0);

    // Dua getOrGenerate konkuren saat absen -> tepat 1 materi menang.
    store.failStrictRead = false;
    final gateEntered = Completer<void>();
    final gateRelease = Completer<void>();
    var held = false;
    store.onBeforeCasSave = (expected, next, _) async {
      if (!held && expected == null && next.groupId == groupId) {
        held = true;
        gateEntered.complete();
        await gateRelease.future;
      }
    };

    final fA = e2eeA.getOrGenerateOurSenderKey(groupId);
    await gateEntered.future;
    final fB = e2eeB.getOrGenerateOurSenderKey(groupId);
    gateRelease.complete();

    final rA = await fA;
    final rB = await fB;
    expect(store.casSaveWins, 1);
    expect(rA.keyId, rB.keyId);
    expect(rA.signingPublicKeyBytes, rB.signingPublicKeyBytes);
  });

  test('ledger_encrypt_ratchet_cas_no_counter_reuse_cross_instance', () async {
    final store = _FailableLedgerStore();
    final e2eeA = GroupE2eeService(store: store);
    final e2eeB = GroupE2eeService(store: store);

    const groupId = 'grp-c4-ratchet-cas';
    await e2eeA.generateSenderKey(groupId, keyId: 1);

    final gateEntered = Completer<void>();
    final gateRelease = Completer<void>();
    var held = false;
    store.onBeforeCasSave = (expected, next, exact) async {
      if (!held && exact && next.groupId == groupId) {
        held = true;
        gateEntered.complete();
        await gateRelease.future;
      }
    };

    final fA = e2eeA.encryptGroupMessage(
      groupId: groupId,
      senderId: 'alice',
      plaintext: 'pesan-a',
    );
    await gateEntered.future;
    final fB = e2eeB.encryptGroupMessage(
      groupId: groupId,
      senderId: 'alice',
      plaintext: 'pesan-b',
    );
    gateRelease.complete();

    final results = await Future.wait([
      fA.then<Object>((e) => e, onError: (Object e) => e),
      fB.then<Object>((e) => e, onError: (Object e) => e),
    ]);
    final envelopes = results.whereType<GroupMessageEnvelope>().toList();
    final staleErrors =
        results.whereType<SenderKeyStaleEpochException>().toList();

    expect(envelopes.length, 1);
    expect(staleErrors.length, 1);
    expect(envelopes.single.counter, 0);
    expect((await store.getOurSenderKeyStrict(groupId))!.counter, 1);
  });
}
