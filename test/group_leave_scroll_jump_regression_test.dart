import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/features/chat/screens/chat_screen.dart';
import 'package:mekaar_chat/features/chat/utils/chat_jump.dart';
import 'package:mekaar_chat/features/chat/utils/chat_key_registry.dart';

Message _makeMsg({
  required String id,
  required String senderId,
  required String content,
  required DateTime createdAt,
  MessageType type = MessageType.text,
  String? replyToId,
  bool isDeleted = false,
  bool isSilentDeleted = false,
  bool isControlEvent = false,
  DateTime? autoDeleteAt,
}) {
  return Message(
    id: id,
    roomId: 'room-group-1',
    senderId: senderId,
    content: content,
    type: type,
    replyToId: replyToId,
    isDeleted: isDeleted,
    isSilentDeleted: isSilentDeleted,
    isControlEvent: isControlEvent,
    autoDeleteAt: autoDeleteAt,
    createdAt: createdAt,
    updatedAt: createdAt,
  );
}

void main() {
  group('findOldestVisibleUnreadMessage (anti-lompat riwayat grup)', () {
    final yesterday = DateTime.parse('2026-12-26T07:02:00Z');
    final todayReadAt = DateTime.parse('2026-12-27T00:47:00Z');
    final nowUtc = DateTime.parse('2026-12-27T00:49:00Z');

    test(
      'mengabaikan pesan permintaan kirim ulang grup agar tidak memicu lompatan ke riwayat sebelum hari ini',
      () {
        final messages = [
          _makeMsg(
            id: 'old_unrecoverable',
            senderId: 'bob',
            content: GroupE2eeService.unrecoverableCounterSentinel,
            createdAt: yesterday,
          ),
          _makeMsg(
            id: 'today_read',
            senderId: 'bob',
            content: 'Iya',
            createdAt: DateTime.parse('2026-12-27T00:46:30Z'),
          ),
          _makeMsg(
            id: 'hidden_resend_req',
            senderId: 'bob',
            content: GroupE2eeService.groupResendRequestText,
            replyToId: 'old_unrecoverable',
            createdAt: DateTime.parse('2026-12-27T00:48:00Z'),
          ),
        ];

        final result = findOldestVisibleUnreadMessage(
          messages: messages,
          currentUserId: 'me',
          entryLastReadAt: todayReadAt,
          isGroup: true,
          nowUtc: nowUtc,
        );

        expect(result, isNull);
      },
    );

    test(
      'melewati resend-request tersembunyi dan memilih pesan tampak tertua yang benar-benar belum dibaca',
      () {
        final messages = [
          _makeMsg(
            id: 'hidden_resend_req',
            senderId: 'bob',
            content: GroupE2eeService.groupResendRequestText,
            replyToId: 'old_unrecoverable',
            createdAt: DateTime.parse('2026-12-27T00:47:30Z'),
          ),
          _makeMsg(
            id: 'visible_unread_1',
            senderId: 'salma',
            content: 'Halo semua',
            createdAt: DateTime.parse('2026-12-27T00:48:10Z'),
          ),
          _makeMsg(
            id: 'visible_unread_2',
            senderId: 'bob',
            content: 'Siap',
            createdAt: DateTime.parse('2026-12-27T00:48:40Z'),
          ),
        ];

        final result = findOldestVisibleUnreadMessage(
          messages: messages,
          currentUserId: 'me',
          entryLastReadAt: todayReadAt,
          isGroup: true,
          nowUtc: nowUtc,
        );

        expect(result?.id, equals('visible_unread_1'));
      },
    );

    test(
      'mengabaikan pesan terhapus, silent-deleted, control event, kedaluwarsa, dan hidden lokal',
      () {
        final messages = [
          _makeMsg(
            id: 'deleted_msg',
            senderId: 'bob',
            content: 'terhapus',
            isDeleted: true,
            createdAt: DateTime.parse('2026-12-27T00:47:10Z'),
          ),
          _makeMsg(
            id: 'silent_msg',
            senderId: 'bob',
            content: 'silent',
            isSilentDeleted: true,
            createdAt: DateTime.parse('2026-12-27T00:47:20Z'),
          ),
          _makeMsg(
            id: 'control_msg',
            senderId: 'bob',
            content: '{}',
            isControlEvent: true,
            createdAt: DateTime.parse('2026-12-27T00:47:30Z'),
          ),
          _makeMsg(
            id: 'expired_msg',
            senderId: 'bob',
            content: 'sementara',
            autoDeleteAt: DateTime.parse('2026-12-27T00:48:00Z'),
            createdAt: DateTime.parse('2026-12-27T00:47:40Z'),
          ),
          _makeMsg(
            id: 'pending_hidden_msg',
            senderId: 'bob',
            content: 'disembunyikan',
            createdAt: DateTime.parse('2026-12-27T00:47:50Z'),
          ),
          _makeMsg(
            id: 'my_own_msg',
            senderId: 'me',
            content: 'pesan sendiri',
            createdAt: DateTime.parse('2026-12-27T00:48:10Z'),
          ),
        ];

        final result = findOldestVisibleUnreadMessage(
          messages: messages,
          currentUserId: 'me',
          entryLastReadAt: todayReadAt,
          isGroup: true,
          hiddenMessageIds: const {'pending_hidden_msg'},
          nowUtc: nowUtc,
        );

        expect(result, isNull);
      },
    );
  });

  group('jumpToKeyedItem scroll restoration', () {
    testWidgets(
      'mengembalikan posisi scroll ke 0 (bawah/hari ini) saat key tidak ditemukan pada ListView reverse',
      (tester) async {
        final controller = ScrollController();
        final missingKey = GlobalKey(debugLabel: 'missing_resend_req');

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ListView.builder(
                controller: controller,
                reverse: true,
                itemCount: 40,
                itemBuilder: (context, index) {
                  return SizedBox(
                    height: 80,
                    child: Text('Pesan $index'),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(controller.position.pixels, equals(0.0));
        expect(controller.position.maxScrollExtent, greaterThan(500.0));

        final context = tester.element(find.byType(ListView));
        final future = jumpToKeyedItem(
          context: context,
          controller: controller,
          itemKey: missingKey,
          startFromBottom: true,
          maxSteps: 10,
        );
        await tester.pumpAndSettle();
        final ok = await future;

        expect(ok, isFalse);
        expect(controller.position.pixels, closeTo(0.0, 0.5));
      },
    );

    testWidgets(
      'mengembalikan posisi scroll awal saat jump dibatalkan melalui shouldCancel',
      (tester) async {
        final controller = ScrollController();
        final farKey = GlobalKey(debugLabel: 'far_item');
        var cancelled = false;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ListView.builder(
                controller: controller,
                reverse: true,
                itemCount: 80,
                itemBuilder: (context, index) {
                  return SizedBox(
                    key: index == 75 ? farKey : null,
                    height: 80,
                    child: Text('Pesan $index'),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        controller.jumpTo(220.0);
        await tester.pumpAndSettle();

        final context = tester.element(find.byType(ListView));
        final future = jumpToKeyedItem(
          context: context,
          controller: controller,
          itemKey: farKey,
          startFromBottom: true,
          shouldCancel: () => cancelled,
          maxSteps: 20,
        );
        // Batalkan setelah langkah awal berjalan
        await tester.pump(const Duration(milliseconds: 5));
        cancelled = true;
        await tester.pumpAndSettle();
        final ok = await future;

        expect(ok, isFalse);
        expect(controller.position.pixels, closeTo(220.0, 1.0));
      },
    );
  });

  group('ChatKeyRegistry scope isolation', () {
    test(
      'clearScope pada layar lama tidak menghapus GlobalKey milik layar baru',
      () {
        final oldScope = Object();
        final newScope = Object();

        final oldKey = ChatKeyRegistry.getKeyForScope(oldScope, 'msg_1');
        final newKey = ChatKeyRegistry.getKeyForScope(newScope, 'msg_1');
        expect(identical(oldKey, newKey), isFalse);

        ChatKeyRegistry.clearScope(oldScope);
        final newKeyAfterDispose = ChatKeyRegistry.getKeyForScope(
          newScope,
          'msg_1',
        );
        expect(identical(newKey, newKeyAfterDispose), isTrue);

        ChatKeyRegistry.clearScope(newScope);
      },
    );
  });

  group('Effective last_read_at & structural guards', () {
    test(
      'resolveEffectiveLastReadAt memilih local_last_read_at hari ini saat server last_read_at tertinggal di kemarin',
      () {
        final serverYesterday = DateTime.parse('2026-12-26T09:15:00Z');
        final localToday = DateTime.parse('2026-12-27T00:48:00Z');

        final effective = ChatRepository.resolveEffectiveLastReadAt(
          serverLastReadAt: serverYesterday,
          localLastReadAt: localToday,
        );

        expect(effective, equals(localToday));
      },
    );

    test(
      'getMyLastRead menggabungkan local_last_read_at dan _jumpToMessage menghentikan lompatan saat targetIndex == -1',
      () {
        final repoSrc = File(
          'lib/data/repositories/chat_repository.dart',
        ).readAsStringSync();
        final getMyLastReadIdx = repoSrc.indexOf(
          'Future<DateTime?> getMyLastRead(',
        );
        expect(getMyLastReadIdx, greaterThan(-1));
        final getMyLastReadSlice = repoSrc.substring(
          getMyLastReadIdx,
          getMyLastReadIdx + 950,
        );
        expect(getMyLastReadSlice, contains('getRoomLocalLastReadAt'));
        expect(getMyLastReadSlice, contains('resolveEffectiveLastReadAt'));

        final screenSrc = File(
          'lib/features/chat/screens/chat_screen.dart',
        ).readAsStringSync();
        final jumpIdx = screenSrc.indexOf('Future<void> _jumpToMessage(');
        expect(jumpIdx, greaterThan(-1));
        final jumpCallIdx = screenSrc.indexOf('await jumpToKeyedItem(', jumpIdx);
        expect(jumpCallIdx, greaterThan(jumpIdx));
        final beforeJumpSlice = screenSrc.substring(jumpIdx, jumpCallIdx);
        expect(beforeJumpSlice, contains('if (targetIndex == -1)'));
        expect(beforeJumpSlice, contains('ChatItemKind.mediaAlbum'));
      },
    );
  });
}
