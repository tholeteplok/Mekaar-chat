import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';

class _FakeDirectChatRepository implements ChatRepository {
  int sentCount = 0;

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
    sentCount++;
    final now = DateTime.parse('2026-12-22T15:00:00Z');
    return Message(
      id: 'msg_$sentCount',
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
  });

  group('ed25519_identity_key_publish_and_skdm', () {
    test(
      'tidak menandai markMembersDistributed saat publikasi ed25519_identity_key gagal, dan menandai setelah berhasil',
      () async {
        final store = InMemorySenderKeyStore();
        final e2ee = GroupE2eeService(store: store);
        final repo = _FakeDirectChatRepository();
        final service = GroupKeyDistributionService(
          senderKeyStore: store,
          groupE2eeService: e2ee,
          chatRepository: repo,
          membershipVerifier: (_, _, _) async => true,
        );

        const groupId = 'group-181';
        const alice = 'alice';
        const bob = 'bob';

        final record = await e2ee.generateSenderKey(groupId, keyId: 1);

        // 1. Gagal publish ed25519_identity_key -> D1: 0 SKDM dikirim & bob TIDAK ditandai distributed
        service.identityKeyPublisherOverrideForTest = (_, _) async => false;
        await service.distributeSenderKeyToGroupMembers(
          groupId: groupId,
          currentUserId: alice,
          memberUserIds: const [bob],
        );
        expect(repo.sentCount, 0);
        final distAfterFail = await store.getDistributedMemberIds(
          groupId,
          record.keyId,
        );
        expect(distAfterFail, isNot(contains(bob)));

        // 2. Publish ed25519_identity_key berhasil -> SKDM dikirim & bob ditandai distributed
        service.identityKeyPublisherOverrideForTest = (_, _) async => true;
        await service.distributeSenderKeyToGroupMembers(
          groupId: groupId,
          currentUserId: alice,
          memberUserIds: const [bob],
        );
        expect(repo.sentCount, 1);
        final distAfterSuccess = await store.getDistributedMemberIds(
          groupId,
          record.keyId,
        );
        expect(distAfterSuccess, contains(bob));
      },
    );

    test(
      'pemeriksaan struktural migrasi 181, probe SQL, dan pemisahan update di E2eeService',
      () {
        final migFile = File(
          'supabase/migrations/181_grant_update_profiles_ed25519_identity_key.sql',
        );
        expect(migFile.existsSync(), isTrue);
        final sql = migFile.readAsStringSync();
        expect(
          sql,
          contains(
            'GRANT UPDATE (ed25519_identity_key) ON public.profiles TO authenticated;',
          ),
        );

        final probeFile = File(
          'supabase/probes/probe_ed25519_identity_key_181.sql',
        );
        expect(probeFile.existsSync(), isTrue);
        final probeSql = probeFile.readAsStringSync();
        expect(probeSql, contains('BEGIN;'));
        expect(probeSql, contains('ROLLBACK;'));
        expect(probeSql, contains('01_column_privilege_granted'));
        expect(probeSql, contains('03_privileged_column_still_denied'));

        final e2eeCode =
            File('lib/data/services/e2ee_service.dart').readAsStringSync();
        expect(
          e2eeCode,
          isNot(contains("updateData['ed25519_identity_key']")),
        );
        expect(
          e2eeCode,
          contains("update({'ed25519_identity_key': ed25519PubB64})"),
        );

        final listenerCode = File(
          'lib/features/chat/providers/app_realtime_listener.dart',
        ).readAsStringSync();
        expect(
          listenerCode,
          contains('E2eeService.instance.ensureIdentity()'),
        );

        final distCode = File(
          'lib/data/services/group_key_distribution_service.dart',
        ).readAsStringSync();
        expect(distCode, contains('_terminalControlIdsCache'));
        expect(distCode, contains('_terminalControlIdsCache.clear()'));
        expect(distCode, contains('markControlMessagesTerminal([msgId])'));
      },
    );
  });
}
