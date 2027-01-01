import 'dart:async';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeQueryBuilder implements SupabaseQueryBuilder {
  _FakeQueryBuilder(this._rows);

  final List<Map<String, dynamic>> _rows;

  @override
  PostgrestFilterBuilder<List<Map<String, dynamic>>> select([
    String columns = '*',
  ]) =>
      _FakeFilterBuilder(List<Map<String, dynamic>>.from(_rows));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// ignore: must_be_immutable
class _FakeFilterBuilder
    implements PostgrestFilterBuilder<List<Map<String, dynamic>>> {
  _FakeFilterBuilder(this._rows);

  List<Map<String, dynamic>> _rows;

  @override
  PostgrestFilterBuilder<List<Map<String, dynamic>>> eq(
    String column,
    Object value,
  ) {
    _rows = _rows.where((r) => r[column] == value).toList();
    return this;
  }

  @override
  PostgrestFilterBuilder<List<Map<String, dynamic>>> neq(
    String column,
    Object value,
  ) {
    _rows = _rows.where((r) => r[column] != value).toList();
    return this;
  }

  @override
  PostgrestTransformBuilder<List<Map<String, dynamic>>> order(
    String column, {
    bool ascending = false,
    bool nullsFirst = false,
    String? referencedTable,
  }) {
    _rows.sort((a, b) {
      final av = a[column]?.toString() ?? '';
      final bv = b[column]?.toString() ?? '';
      return ascending ? av.compareTo(bv) : bv.compareTo(av);
    });
    return this;
  }

  @override
  PostgrestTransformBuilder<List<Map<String, dynamic>>> limit(
    int count, {
    String? referencedTable,
  }) {
    if (_rows.length > count) {
      _rows = _rows.sublist(0, count);
    }
    return this;
  }

  @override
  Stream<List<Map<String, dynamic>>> asStream() => Stream.value(_rows);

  @override
  Future<List<Map<String, dynamic>>> catchError(
    Function onError, {
    bool Function(Object error)? test,
  }) =>
      Future.value(_rows).catchError(onError, test: test);

  @override
  Future<R> then<R>(
    FutureOr<R> Function(List<Map<String, dynamic>> value) onValue, {
    Function? onError,
  }) =>
      Future.value(_rows).then(onValue, onError: onError);

  @override
  Future<List<Map<String, dynamic>>> timeout(
    Duration timeLimit, {
    FutureOr<List<Map<String, dynamic>>> Function()? onTimeout,
  }) =>
      Future.value(_rows).timeout(timeLimit, onTimeout: onTimeout);

  @override
  Future<List<Map<String, dynamic>>> whenComplete(
    FutureOr<void> Function() action,
  ) =>
      Future.value(_rows).whenComplete(action);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSupabaseClient implements SupabaseClient {
  _FakeSupabaseClient({
    required this.messagesRows,
    required this.hiddenRows,
  });

  final List<Map<String, dynamic>> messagesRows;
  final List<Map<String, dynamic>> hiddenRows;

  @override
  SupabaseQueryBuilder from(String table) {
    if (table == 'hidden_messages') {
      return _FakeQueryBuilder(hiddenRows);
    }
    if (table == 'messages') {
      return _FakeQueryBuilder(messagesRows);
    }
    return _FakeQueryBuilder(const []);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSupabaseService implements SupabaseService {
  _FakeSupabaseService({
    required this.uid,
    required this.fakeClient,
  });

  final String uid;
  final _FakeSupabaseClient fakeClient;

  @override
  String? get currentUserId => uid;

  @override
  SupabaseClient get client => fakeClient;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingDirectChatRepo implements ChatRepository {
  final List<String> decryptOrder = [];
  final List<String> hiddenIds = [];
  final List<String> sentPayloads = [];
  bool throwFreezeOnSend = false;
  Future<DirectMessageDecryptResult> Function(String roomId, Message msg)?
      onDecrypt;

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
    if (throwFreezeOnSend) {
      throw const ProtocolV2IdentityFreezeException(
        peerUserId: 'peer',
        message: 'Frozen verified peer',
      );
    }
    sentPayloads.add(content);
    final now = DateTime.parse('2026-12-23T01:00:00Z');
    return Message(
      id: 'sent_${sentPayloads.length}',
      roomId: roomId,
      senderId: 'alice',
      content: content,
      type: type,
      isControlEvent: true,
      createdAt: now,
      updatedAt: now,
    );
  }

  @override
  Future<DirectMessageDecryptResult> decryptAndHandleDirectMessage({
    required String roomId,
    required Message msg,
    String? currentUserId,
    bool triggerGroupRetry = true,
  }) async {
    decryptOrder.add(msg.id);
    if (onDecrypt != null) {
      return onDecrypt!(roomId, msg);
    }
    return const DirectMessageDecryptResult(
      content: '',
      isControl: true,
      handledByControl: true,
      shouldHidePermanently: true,
    );
  }

  @override
  Future<void> hideMessageForMe(String messageId, {String? roomId}) async {
    hiddenIds.add(messageId);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Audit Grup E2EE: Counter Monotonicity & Backfill', () {
    test(
      'registerSenderKeyState mempertahankan counter 0 saat SKDM counter lebih tinggi tiba belakangan',
      () async {
        final aliceStore = InMemorySenderKeyStore();
        final bobStore = InMemorySenderKeyStore();
        final aliceCrypto = GroupE2eeService(store: aliceStore);
        final bobCrypto = GroupE2eeService(store: bobStore);

        const groupId = 'grp-mono-1';
        const alice = 'alice';

        final rec0 = await aliceCrypto.generateSenderKey(groupId, keyId: 1);
        final env0 = await aliceCrypto.encryptGroupMessage(
          groupId: groupId,
          senderId: alice,
          plaintext: 'pesan-0',
        );
        final env1 = await aliceCrypto.encryptGroupMessage(
          groupId: groupId,
          senderId: alice,
          plaintext: 'pesan-1',
        );
        final env2 = await aliceCrypto.encryptGroupMessage(
          groupId: groupId,
          senderId: alice,
          plaintext: 'pesan-2',
        );
        final rec3 = await aliceStore.getOurSenderKey(groupId);
        expect(rec3!.counter, 3);

        // Bob mendaftarkan SKDM awal (counter 0)
        await bobCrypto.registerSenderKeyState(
          groupId: groupId,
          senderId: alice,
          keyId: 1,
          chainKey: rec0.chainKey,
          signingPublicKeyBytes: rec0.signingPublicKeyBytes,
          counter: 0,
        );

        // Auto-reply SKDM counter 3 tiba belakangan -> TIDAK boleh menimpa counter 0!
        await bobCrypto.registerSenderKeyState(
          groupId: groupId,
          senderId: alice,
          keyId: 1,
          chainKey: rec3.chainKey,
          signingPublicKeyBytes: rec3.signingPublicKeyBytes,
          counter: 3,
        );

        final state = await bobStore.getSenderState(groupId, alice, 1);
        expect(state!.counter, 0);

        expect(
          await bobCrypto.decryptGroupMessage(
            groupId: groupId,
            senderId: alice,
            envelope: env0,
          ),
          'pesan-0',
        );
        expect(
          await bobCrypto.decryptGroupMessage(
            groupId: groupId,
            senderId: alice,
            envelope: env1,
          ),
          'pesan-1',
        );
        expect(
          await bobCrypto.decryptGroupMessage(
            groupId: groupId,
            senderId: alice,
            envelope: env2,
          ),
          'pesan-2',
        );
      },
    );

    test(
      'registerSenderKeyState mem-backfill skipped keys 0..2 tanpa memundurkan counter 3 saat HKDF cocok',
      () async {
        final aliceStore = InMemorySenderKeyStore();
        final bobStore = InMemorySenderKeyStore();
        final aliceCrypto = GroupE2eeService(store: aliceStore);
        final bobCrypto = GroupE2eeService(store: bobStore);

        const groupId = 'grp-backfill-1';
        const alice = 'alice';

        final rec0 = await aliceCrypto.generateSenderKey(groupId, keyId: 1);
        final env0 = await aliceCrypto.encryptGroupMessage(
          groupId: groupId,
          senderId: alice,
          plaintext: 'awal-0',
        );
        final env1 = await aliceCrypto.encryptGroupMessage(
          groupId: groupId,
          senderId: alice,
          plaintext: 'awal-1',
        );
        final env2 = await aliceCrypto.encryptGroupMessage(
          groupId: groupId,
          senderId: alice,
          plaintext: 'awal-2',
        );
        final rec3 = await aliceStore.getOurSenderKey(groupId);
        expect(rec3!.counter, 3);

        // Bob terlanjur menyimpan auto-reply SKDM counter 3 terlebih dahulu
        await bobCrypto.registerSenderKeyState(
          groupId: groupId,
          senderId: alice,
          keyId: 1,
          chainKey: rec3.chainKey,
          signingPublicKeyBytes: rec3.signingPublicKeyBytes,
          counter: 3,
        );

        // SKDM palsu (chainKey acak) -> ditolak, tidak mem-backfill
        await bobCrypto.registerSenderKeyState(
          groupId: groupId,
          senderId: alice,
          keyId: 1,
          chainKey: List<int>.filled(32, 0x99),
          signingPublicKeyBytes: rec0.signingPublicKeyBytes,
          counter: 0,
        );
        expect(await bobStore.getSkippedKeyCount(groupId, alice, 1), 0);

        // SKDM dengan signingPublicKey berbeda -> ditolak, state tidak tertimpa
        await bobCrypto.registerSenderKeyState(
          groupId: groupId,
          senderId: alice,
          keyId: 1,
          chainKey: rec0.chainKey,
          signingPublicKeyBytes: List<int>.filled(32, 0x42),
          counter: 0,
        );
        expect(await bobStore.getSkippedKeyCount(groupId, alice, 1), 0);

        // SKDM sah counter 0 tiba/pulih -> backfill 0..2, counter tetap 3!
        await bobCrypto.registerSenderKeyState(
          groupId: groupId,
          senderId: alice,
          keyId: 1,
          chainKey: rec0.chainKey,
          signingPublicKeyBytes: rec0.signingPublicKeyBytes,
          counter: 0,
        );

        final state = await bobStore.getSenderState(groupId, alice, 1);
        expect(state!.counter, 3);
        expect(await bobStore.getSkippedKeyCount(groupId, alice, 1), 3);

        expect(
          await bobCrypto.decryptGroupMessage(
            groupId: groupId,
            senderId: alice,
            envelope: env0,
          ),
          'awal-0',
        );
        expect(
          await bobCrypto.decryptGroupMessage(
            groupId: groupId,
            senderId: alice,
            envelope: env1,
          ),
          'awal-1',
        );
        expect(
          await bobCrypto.decryptGroupMessage(
            groupId: groupId,
            senderId: alice,
            envelope: env2,
          ),
          'awal-2',
        );
      },
    );
  });

  group('Audit Grup E2EE: Persistent Rescue, Old Ratchet & Guest Gate', () {
    test(
      'rescue memproses is_control_event=true yang ter-hide secara kronologis, mencatat terminal persisten, dan mematuhi gerbang Guest',
      () async {
        final now = DateTime.now().toUtc();
        final t1 = now.subtract(const Duration(minutes: 10)).toIso8601String();
        final t2 = now.subtract(const Duration(minutes: 5)).toIso8601String();
        final t3 = now.subtract(const Duration(minutes: 3)).toIso8601String();
        final t4 = now.subtract(const Duration(minutes: 2)).toIso8601String();

        final messagesRows = <Map<String, dynamic>>[
          // Sengaja tidak berurutan untuk menguji pengurutan kronologis ASC
          {
            'id': 'ctrl_new',
            'room_id': 'dm_alice',
            'sender_id': 'alice',
            'content': '{"v":1,"a":"xchacha20poly1305","ct":"abc"}',
            'msg_type': 'system',
            'is_encrypted': true,
            'encryption_version': 0,
            'is_control_event': true,
            'is_deleted': false,
            'is_silent_deleted': false,
            'created_at': t2,
            'updated_at': t2,
          },
          {
            'id': 'ctrl_old',
            'room_id': 'dm_alice',
            'sender_id': 'alice',
            'content': '{"v":1,"a":"xchacha20poly1305","ct":"def"}',
            'msg_type': 'system',
            'is_encrypted': true,
            'encryption_version': 0,
            'is_control_event': true,
            'is_deleted': false,
            'is_silent_deleted': false,
            'created_at': t1,
            'updated_at': t1,
          },
          {
            'id': 'ctrl_old_ratchet',
            'room_id': 'dm_alice',
            'sender_id': 'alice',
            'content': '{"v":1,"a":"xchacha20poly1305","ct":"old"}',
            'msg_type': 'system',
            'is_encrypted': true,
            'encryption_version': 0,
            'is_control_event': true,
            'is_deleted': false,
            'is_silent_deleted': false,
            'created_at': t3,
            'updated_at': t3,
          },
          {
            'id': 'ctrl_transient',
            'room_id': 'dm_alice',
            'sender_id': 'alice',
            'content': '{"v":1,"a":"xchacha20poly1305","ct":"tmp"}',
            'msg_type': 'system',
            'is_encrypted': true,
            'encryption_version': 0,
            'is_control_event': true,
            'is_deleted': false,
            'is_silent_deleted': false,
            'created_at': t4,
            'updated_at': t4,
          },
          {
            'id': 'ctrl_guest_cloaked',
            'room_id': 'dm_vault',
            'sender_id': 'vault_peer',
            'content': '{"v":1,"a":"xchacha20poly1305","ct":"sec"}',
            'msg_type': 'system',
            'is_encrypted': true,
            'encryption_version': 0,
            'is_control_event': true,
            'is_deleted': false,
            'is_silent_deleted': false,
            'created_at': t4,
            'updated_at': t4,
          },
        ];

        // Semua baris kontrol terlanjur masuk hidden_messages oleh bug short-circuit lama
        final hiddenRows = messagesRows
            .map((r) => {'message_id': r['id'], 'profile_id': 'bob'})
            .toList();

        final store = InMemorySenderKeyStore();
        final repo = _RecordingDirectChatRepo();
        final fakeClient = _FakeSupabaseClient(
          messagesRows: messagesRows,
          hiddenRows: hiddenRows,
        );
        final fakeSupa = _FakeSupabaseService(uid: 'bob', fakeClient: fakeClient);

        repo.onDecrypt = (roomId, msg) async {
          if (msg.id == 'ctrl_old_ratchet') {
            return const DirectMessageDecryptResult(
              content: E2eeService.undecryptableSentinel,
              isUndecryptable: true,
              isPermanentDecryptFailure: true,
              isControl: true,
            );
          }
          if (msg.id == 'ctrl_transient') {
            return const DirectMessageDecryptResult(
              content: E2eeService.undecryptableSentinel,
              isUndecryptable: true,
              isPermanentDecryptFailure: false,
              isControl: true,
            );
          }
          return const DirectMessageDecryptResult(
            content: '',
            isControl: true,
            handledByControl: true,
            shouldHidePermanently: true,
          );
        };

        final svc = GroupKeyDistributionService(
          senderKeyStore: store,
          groupE2eeService: GroupE2eeService(store: store),
          chatRepository: repo,
          supabaseService: fakeSupa,
        );

        final count = await svc.syncPendingControlMessages(
          isGuestCloaked: (roomId) => roomId == 'dm_vault',
        );

        expect(count, 2);
        // Kronologis ASC: ctrl_old dulu sebelum ctrl_new! Room vault dilewati!
        expect(
          repo.decryptOrder,
          ['ctrl_old', 'ctrl_new', 'ctrl_old_ratchet', 'ctrl_transient'],
        );

        final terminal = await store.getTerminalControlMessageIds();
        expect(terminal, containsAll(['ctrl_old', 'ctrl_new', 'ctrl_old_ratchet']));
        expect(terminal, isNot(contains('ctrl_transient')));
        expect(terminal, isNot(contains('ctrl_guest_cloaked')));

        // Putaran ke-2 (bahkan setelah cache RAM dibersihkan) hanya mencoba ctrl_transient
        repo.decryptOrder.clear();
        svc.clearSession();
        await svc.syncPendingControlMessages(
          isGuestCloaked: (roomId) => roomId == 'dm_vault',
        );
        expect(repo.decryptOrder, ['ctrl_transient']);
      },
    );
  });

  group('Audit Grup E2EE: Guard Statis & Migrasi 182', () {
    test(
      'short-circuit pra-dekripsi terhapus dan migrasi 182 memblokir grup',
      () {
        final notifSrc = File(
          'lib/features/chat/providers/message_notification_listener.dart',
        ).readAsStringSync();
        expect(
          notifSrc,
          contains('(!isEncrypted || rawContent.isEmpty)'),
        );

        final repoSrc = File(
          'lib/data/repositories/chat_repository.dart',
        ).readAsStringSync();
        expect(repoSrc, contains('if (await isGroupRoom(roomId)) return false;'));
        expect(
          repoSrc,
          contains('!isGroupFailureSentinel &&'),
        );

        final mig182 = File(
          'supabase/migrations/182_block_group_upgrade_v2_until_wired.sql',
        ).readAsStringSync();
        expect(mig182, contains("IF v_room_type = 'group' THEN"));
        expect(mig182, contains("USING ERRCODE = '42501';"));
        expect(mig182, isNot(contains('updated_at = NOW()')));

        final gkdSrc = File(
          'lib/data/services/group_key_distribution_service.dart',
        ).readAsStringSync();
        expect(gkdSrc, contains('SkdmFailureReason.peerIdentityFrozen'));
        expect(gkdSrc, isNot(contains('await buildSignedSkdm(')));
      },
    );
  });

  group('Audit Grup E2EE: Diagnostic Freeze pada Pengiriman SKDM', () {
    test(
      'mencatat peerIdentityFrozen dan tidak menandai distributed saat 1:1 frozen',
      () async {
        final store = InMemorySenderKeyStore();
        FlutterSecureStorage.setMockInitialValues({});
        final e2ee = GroupE2eeService(store: store);
        final repo = _RecordingDirectChatRepo()..throwFreezeOnSend = true;
        final svc = GroupKeyDistributionService(
          senderKeyStore: store,
          groupE2eeService: e2ee,
          chatRepository: repo,
          membershipVerifier: (_, _, _) async => true,
        );
        svc.identityKeyPublisherOverrideForTest = (_, _) async => true;

        await svc.distributeSenderKeyToGroupMembers(
          groupId: 'grp-frozen',
          currentUserId: 'alice',
          memberUserIds: const ['bob'],
        );

        expect(svc.lastFailureReason, SkdmFailureReason.peerIdentityFrozen);
        expect(
          await store.getDistributedMemberIds('grp-frozen', 1),
          isNot(contains('bob')),
        );
      },
    );
  });
}
