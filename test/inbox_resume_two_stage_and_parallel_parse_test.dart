import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Inbox resume two-stage & parallel parse', () {
    test('inbox_resume_badge_tidak_menunggu_parse_seluruh_room', () async {
      final repo = ChatRepository(SupabaseService());
      final decryptGate = Completer<void>();
      var decryptStarted = 0;
      var bootstrapWaitCalls = 0;
      List<Map<String, dynamic>>? stage1Snapshot;

      final rpcList = List<Map<String, dynamic>>.generate(8, (i) {
        final isUnreadRoom = i == 0;
        final isV2Room = i == 1;
        return {
          'id': 'room_$i',
          'name': 'User $i',
          'avatar': 'U',
          'isGroup': false,
          'encryptionVersion': isV2Room ? 2 : 0,
          'unreadCount': isUnreadRoom ? 2 : 0,
          'timestamp': '2026-12-24T00:1${7 - i}:00Z',
          'otherLastReadAt': '2026-12-24T00:00:00Z',
          'lastMessage': {
            'id': 'msg_$i',
            'senderId': 'peer_$i',
            'content': i < 4 ? 'ciphertext_$i' : 'plaintext_$i',
            'msgType': 'text',
            'isEncrypted': i < 4,
          },
        };
      });

      final parseFuture = repo.parseInboxRpcResultForTest(
        rpcList: rpcList,
        userId: 'me',
        onInitialInboxReady: (fastRooms) {
          stage1Snapshot = fastRooms;
        },
        resolveUnreadOverride: ({
          required roomId,
          required serverUnreadCount,
          required lastMessageTime,
        }) async =>
            serverUnreadCount,
        loadLastLocalOverride: (_) async => null,
        waitForV2BootstrapOverride: () async {
          bootstrapWaitCalls++;
          return true;
        },
        resolveLastMessageOverride: ({
          required roomId,
          required isGroup,
          required contentSource,
          required localMsg,
          required isUnreadFromOther,
        }) async {
          decryptStarted++;
          await decryptGate.future;
          return 'decrypted_$roomId';
        },
      );

      // Give Stage 1 microtasks time to complete while decryptGate is STILL blocked.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(stage1Snapshot, isNotNull);
      expect(stage1Snapshot, hasLength(8));
      expect(stage1Snapshot!.first['id'], 'room_0');
      expect(stage1Snapshot!.first['unreadCount'], 2);
      expect(stage1Snapshot!.first['lastMessage'], '🔒 Pesan baru');
      expect(bootstrapWaitCalls, 1);

      // Now unblock Stage 2 decryption.
      decryptGate.complete();
      final finalRooms = await parseFuture;
      expect(decryptStarted, 4);
      expect(finalRooms[0]['lastMessage'], 'decrypted_room_0');
      expect(finalRooms[1]['lastMessage'], 'decrypted_room_1');
      expect(finalRooms[4]['lastMessage'], 'plaintext_4');
    });

    test('interleaving_realtime_message_during_stage2_not_overwritten', () {
      final t09 = DateTime.parse('2026-12-24T00:09:00Z');
      final t10 = DateTime.parse('2026-12-24T00:10:00Z');
      final t11 = DateTime.parse('2026-12-24T00:11:00Z');

      // Active state after Stage 1:
      // - roomA got a newer Realtime message at 07:11 (unread 2)
      // - roomB was marked read locally (unread 0)
      final current = <Map<String, dynamic>>[
        {
          'id': 'roomA',
          'timestamp': t11,
          'unreadCount': 2,
          'lastMessage': 'Pesan lebih baru',
          'lastMessageSenderId': 'other',
        },
        {
          'id': 'roomB',
          'timestamp': t09,
          'unreadCount': 0,
          'lastMessage': '🔒 Pesan baru',
          'lastMessageSenderId': 'other',
        },
      ];

      // Stage 2 finishes with older roomA preview and roomB decrypted preview
      final incomingStage2 = <Map<String, dynamic>>[
        {
          'id': 'roomA',
          'timestamp': t10,
          'unreadCount': 1,
          'lastMessage': 'Pesan lama 07:10',
        },
        {
          'id': 'roomB',
          'timestamp': t09,
          'unreadCount': 1,
          'lastMessage': 'Halo B',
        },
      ];

      final merged = ChatRoomsNotifier.mergeRefreshedRoomsPreservingNewer(
        currentRooms: current,
        incomingRooms: incomingStage2,
        onlyPatchPreviews: true,
      );

      final roomA = merged.firstWhere((r) => r['id'] == 'roomA');
      final roomB = merged.firstWhere((r) => r['id'] == 'roomB');
      expect(roomA['lastMessage'], 'Pesan lebih baru');
      expect(roomA['timestamp'], t11);
      expect(roomA['unreadCount'], 2);
      expect(roomB['lastMessage'], 'Halo B');
      expect(roomB['unreadCount'], 0);
    });

    test(
      'structural_no_serial_network_await_in_inbox_parse_and_parallel_mark_read',
      () {
        final repoSrc = File(
          'lib/data/repositories/chat_repository.dart',
        ).readAsStringSync();
        final parseIdx = repoSrc.indexOf(
          'Future<List<Map<String, dynamic>>> _parseInboxRpcResult(',
        );
        expect(parseIdx, greaterThan(0));
        final parseSection = repoSrc.substring(parseIdx, parseIdx + 13500);
        expect(parseSection, contains('Future.wait('));
        expect(parseSection, contains('waitForInFlightBootstrap('));
        expect(parseSection, contains('onInitialInboxReady('));
        expect(parseSection, contains('final chunkResults = await Future.wait('));
        final validFilterEnd = parseSection.indexOf('const stage1ChunkSize = 6;');
        expect(validFilterEnd, greaterThan(0));
        expect(
          parseSection.substring(0, validFilterEnd),
          isNot(contains('await ')),
        );

        final appSrc = File('lib/app.dart').readAsStringSync();
        expect(appSrc, contains('Duration(milliseconds: 150)'));
        expect(
          appSrc,
          isNot(
            contains(
              'await NotificationService.consumeAndSyncNativeMarkReadRooms();',
            ),
          ),
        );
      },
    );
  });
}
