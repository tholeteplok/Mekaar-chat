import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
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
        resolveUnreadOverride:
            ({
          required roomId,
          required serverUnreadCount,
          required lastMessageTime,
            }) async => serverUnreadCount,
        loadLastLocalOverride: (_) async => null,
        waitForV2BootstrapOverride: () async {
          bootstrapWaitCalls++;
          return true;
        },
        resolveLastMessageOverride:
            ({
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
        final parseSection = repoSrc.substring(parseIdx, parseIdx + 16500);
        expect(parseSection, contains('Future.wait('));
        expect(parseSection, contains('waitForInFlightBootstrap('));
        expect(parseSection, contains('onInitialInboxReady('));
        expect(
          parseSection,
          contains('final chunkResults = await Future.wait('),
        );
        final validFilterEnd = parseSection.indexOf(
          'const stage1ChunkSize = 6;',
        );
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

    test('preview_tahap1_cache_foto_tidak_menampilkan_url_mentah', () async {
        final repo = ChatRepository(SupabaseService());
        repo.decryptedContentCache['msg_photo_read'] =
            'https://cdn.example/img1.jpg';
        repo.decryptedContentCache['msg_photo_unread'] =
            'https://cdn.example/img2.jpg';

        var decryptStarted = 0;
        List<Map<String, dynamic>>? stage1Snapshot;

        final rpcList = <Map<String, dynamic>>[
          {
            'id': 'room_photo_read',
            'name': 'Foto Read',
            'avatar': 'F',
            'isGroup': false,
            'unreadCount': 0,
            'timestamp': '2026-12-25T10:00:00Z',
            'otherLastReadAt': '2026-12-25T10:00:00Z',
            'lastMessage': {
              'id': 'msg_photo_read',
              'senderId': 'peer_1',
              'content': 'ciphertext_photo_1',
              'msgType': 'image',
              'isEncrypted': true,
            },
          },
          {
            'id': 'room_photo_unread',
            'name': 'Foto Unread',
            'avatar': 'F',
            'isGroup': false,
            'unreadCount': 1,
            'timestamp': '2026-12-25T10:01:00Z',
            'otherLastReadAt': '2026-12-25T10:00:00Z',
            'lastMessage': {
              'id': 'msg_photo_unread',
              'senderId': 'peer_2',
              'content': 'ciphertext_photo_2',
              'msgType': 'image',
              'isEncrypted': true,
            },
          },
        ];

        await repo.parseInboxRpcResultForTest(
          rpcList: rpcList,
          userId: 'me',
          onInitialInboxReady: (fastRooms) => stage1Snapshot = fastRooms,
        resolveUnreadOverride:
            ({
            required roomId,
            required serverUnreadCount,
            required lastMessageTime,
          }) async => serverUnreadCount,
          loadLastLocalOverride: (_) async => null,
        resolveLastMessageOverride:
            ({
            required roomId,
            required isGroup,
            required contentSource,
            required localMsg,
            required isUnreadFromOther,
          }) async {
            decryptStarted++;
            return 'unexpected';
          },
        );

        expect(stage1Snapshot, isNotNull);
        final readRoom = stage1Snapshot!.firstWhere(
          (r) => r['id'] == 'room_photo_read',
        );
        final unreadRoom = stage1Snapshot!.firstWhere(
          (r) => r['id'] == 'room_photo_unread',
        );
        expect(readRoom['lastMessage'], '📷 Foto');
        expect(unreadRoom['lastMessage'], '📷 Foto baru');
      expect(readRoom['lastMessage'].toString().contains('https://'), isFalse);
        expect(
          unreadRoom['lastMessage'].toString().contains('https://'),
          isFalse,
        );
        expect(decryptStarted, 0);
    });

    test('preview_tahap1_lokasi_tidak_menampilkan_koordinat_mentah', () async {
        final repo = ChatRepository(SupabaseService());
        List<Map<String, dynamic>>? stage1Snapshot;

        final localLocTs = DateTime.parse('2026-12-25T10:02:00Z');
        final localLocMsg = Message(
          id: 'msg_loc_local',
          roomId: 'room_loc_local',
          senderId: 'peer_local',
          content: '-6.200000,106.816666',
          type: MessageType.location,
          createdAt: localLocTs,
          updatedAt: localLocTs,
          isEncrypted: true,
        );

        final rpcList = <Map<String, dynamic>>[
          {
            'id': 'room_loc_read',
            'name': 'Loc Read',
            'avatar': 'L',
            'isGroup': false,
            'unreadCount': 0,
            'timestamp': '2026-12-25T10:00:00Z',
            'otherLastReadAt': '2026-12-25T10:00:00Z',
            'lastMessage': {
              'id': 'msg_loc_read',
              'senderId': 'peer_1',
              'content': '-6.200000,106.816666',
              'msgType': 'location',
              'isEncrypted': false,
            },
          },
          {
            'id': 'room_loc_unread',
            'name': 'Loc Unread',
            'avatar': 'L',
            'isGroup': false,
            'unreadCount': 2,
            'timestamp': '2026-12-25T10:01:00Z',
            'otherLastReadAt': '2026-12-25T10:00:00Z',
            'lastMessage': {
              'id': 'msg_loc_unread',
              'senderId': 'peer_2',
              'content': '-6.200000,106.816666',
              'msgType': 'location',
              'isEncrypted': false,
            },
          },
          {
            'id': 'room_loc_local',
            'name': 'Loc Local',
            'avatar': 'L',
            'isGroup': false,
            'unreadCount': 0,
            'timestamp': '2026-12-25T10:02:00Z',
            'otherLastReadAt': '2026-12-25T10:00:00Z',
            'lastMessage': {
              'id': 'msg_loc_local',
              'senderId': 'peer_local',
              'content': 'cipher_loc',
              'msgType': 'location',
              'isEncrypted': true,
            },
          },
          {
            'id': 'room_img_empty',
            'name': 'Img Empty',
            'avatar': 'I',
            'isGroup': false,
            'unreadCount': 0,
            'timestamp': '2026-12-25T10:03:00Z',
            'otherLastReadAt': '2026-12-25T10:00:00Z',
            'lastMessage': {
              'id': 'msg_img_empty',
              'senderId': 'peer_3',
              'content': '',
              'msgType': 'image',
              'isEncrypted': false,
            },
          },
          {
            'id': 'room_loc_empty',
            'name': 'Loc Empty',
            'avatar': 'L',
            'isGroup': false,
            'unreadCount': 0,
            'timestamp': '2026-12-25T10:04:00Z',
            'otherLastReadAt': '2026-12-25T10:00:00Z',
            'lastMessage': {
              'id': 'msg_loc_empty',
              'senderId': 'peer_4',
              'content': '',
              'msgType': 'location',
              'isEncrypted': false,
            },
          },
        ];

        await repo.parseInboxRpcResultForTest(
          rpcList: rpcList,
          userId: 'me',
          onInitialInboxReady: (fastRooms) => stage1Snapshot = fastRooms,
        resolveUnreadOverride:
            ({
            required roomId,
            required serverUnreadCount,
            required lastMessageTime,
          }) async => serverUnreadCount,
          loadLastLocalOverride: (roomId) async =>
              roomId == 'room_loc_local' ? localLocMsg : null,
        resolveLastMessageOverride:
            ({
            required roomId,
            required isGroup,
            required contentSource,
            required localMsg,
            required isUnreadFromOther,
          }) async => 'unexpected',
        );

        expect(stage1Snapshot, isNotNull);
        String previewOf(String id) => stage1Snapshot!
            .firstWhere((r) => r['id'] == id)['lastMessage']
            .toString();

        expect(previewOf('room_loc_read'), '📍 Lokasi');
        expect(previewOf('room_loc_unread'), '📍 Lokasi baru');
        expect(previewOf('room_loc_local'), '📍 Lokasi');
        expect(previewOf('room_img_empty'), '📷 Foto');
        expect(previewOf('room_loc_empty'), '📍 Lokasi');
        expect(previewOf('room_loc_read').contains('-6.200000'), isFalse);
        expect(previewOf('room_loc_local').contains('-6.200000'), isFalse);
        expect(previewOf('room_img_empty').contains('🔒'), isFalse);
        expect(previewOf('room_loc_empty').contains('🔒'), isFalse);
    });

    test(
      'matriks_preview_tahap1_teks_json_sentinel_kontrol_dan_terenkripsi',
      () async {
        final repo = ChatRepository(SupabaseService());
        repo.decryptedContentCache['m_text'] = 'Halo dunia';
        repo.decryptedContentCache['m_caption'] =
            '{"key":"k1","caption":"Catatan foto"}';
        repo.decryptedContentCache['m_doc'] =
            '{"key":"k2","file_name":"laporan.pdf"}';
        repo.decryptedContentCache['m_control'] = '{"type":"group_skdm","v":1}';
        repo.decryptedContentCache['m_sentinel'] =
            E2eeService.undecryptableSentinel;

        final decryptJobs = <String>[];
        List<Map<String, dynamic>>? stage1Snapshot;

        Map<String, dynamic> room({
          required String id,
          required String msgId,
          required String msgType,
          required bool isEncrypted,
          required int unreadCount,
        }) => {
          'id': id,
          'name': id,
          'avatar': 'U',
          'isGroup': false,
          'unreadCount': unreadCount,
          'timestamp': '2026-12-25T10:10:00Z',
          'otherLastReadAt': '2026-12-25T10:00:00Z',
          'lastMessage': {
            'id': msgId,
            'senderId': 'peer',
            'content': isEncrypted ? 'ciphertext_$msgId' : 'plain',
            'msgType': msgType,
            'isEncrypted': isEncrypted,
          },
        };

        await repo.parseInboxRpcResultForTest(
          rpcList: [
            room(
              id: 'r_text',
              msgId: 'm_text',
              msgType: 'text',
              isEncrypted: true,
              unreadCount: 0,
            ),
            room(
              id: 'r_caption',
              msgId: 'm_caption',
              msgType: 'image',
              isEncrypted: true,
              unreadCount: 0,
            ),
            room(
              id: 'r_doc',
              msgId: 'm_doc',
              msgType: 'file',
              isEncrypted: true,
              unreadCount: 0,
            ),
            room(
              id: 'r_control',
              msgId: 'm_control',
              msgType: 'system',
              isEncrypted: true,
              unreadCount: 1,
            ),
            room(
              id: 'r_sentinel',
              msgId: 'm_sentinel',
              msgType: 'text',
              isEncrypted: true,
              unreadCount: 1,
            ),
            room(
              id: 'r_miss_read',
              msgId: 'm_miss_read',
              msgType: 'text',
              isEncrypted: true,
              unreadCount: 0,
            ),
            room(
              id: 'r_miss_unread',
              msgId: 'm_miss_unread',
              msgType: 'text',
              isEncrypted: true,
              unreadCount: 1,
            ),
          ],
          userId: 'me',
          onInitialInboxReady: (fastRooms) => stage1Snapshot = fastRooms,
          resolveUnreadOverride:
              ({
            required roomId,
            required serverUnreadCount,
            required lastMessageTime,
          }) async => serverUnreadCount,
          loadLastLocalOverride: (_) async => null,
          resolveLastMessageOverride:
              ({
            required roomId,
            required isGroup,
            required contentSource,
            required localMsg,
            required isUnreadFromOther,
          }) async {
            decryptJobs.add(roomId);
            return 'decrypted_$roomId';
          },
        );

        String previewOf(String id) => stage1Snapshot!
            .firstWhere((r) => r['id'] == id)['lastMessage']
            .toString();

        expect(previewOf('r_text'), 'Halo dunia');
        expect(previewOf('r_caption'), 'Catatan foto');
        expect(previewOf('r_doc'), '📄 Dokumen');
        expect(previewOf('r_control'), 'Mulai percakapan...');
        expect(previewOf('r_sentinel'), '🔒 Pesan baru');
        expect(previewOf('r_miss_read'), '🔒 Pesan terenkripsi');
        expect(previewOf('r_miss_unread'), '🔒 Pesan baru');
        expect(
          decryptJobs.toSet(),
          equals({'r_sentinel', 'r_miss_read', 'r_miss_unread'}),
        );
      },
    );

    test('structural_no_raw_stage1_preview_assignment_in_chat_repository', () {
        final repoSrc = File(
          'lib/data/repositories/chat_repository.dart',
        ).readAsStringSync();
        expect(repoSrc.contains('lastMessageText = cached;'), isFalse);
        expect(
          repoSrc.contains('lastMessageText = contentSource.content;'),
          isFalse,
        );
        final parseIdx = repoSrc.indexOf(
          'Future<List<Map<String, dynamic>>> _parseInboxRpcResult(',
        );
        expect(parseIdx, greaterThan(0));
        final stage1End = repoSrc.indexOf('if (onInitialInboxReady != null)');
        expect(stage1End, greaterThan(parseIdx));
        final stage1Section = repoSrc.substring(parseIdx, stage1End);
        expect(
        RegExp(
          r'MessagePreviewResolver\.formatChatListPreview\(',
        ).allMatches(stage1Section).length,
          greaterThanOrEqualTo(2),
        );
    });
  });
}
