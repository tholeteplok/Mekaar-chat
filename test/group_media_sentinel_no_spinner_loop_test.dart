import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/utils/e2ee_sentinel_presenter.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/screen_protection_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:mekaar_chat/features/chat/providers/screen_protection_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    clearDecryptedMemoryCacheForTesting();
  });

  group('Media grup sentinel & anti loop spinner', () {
    test('teks sentinel singkat sesuai standar baru', () {
      expect(
        E2eeSentinelPresenter.pendingKeyFreshText,
        'Memulihkan kunci pesan...',
      );
      expect(
        E2eeSentinelPresenter.staleOrUnrecoverableText,
        'Pesan tidak dapat dipulihkan',
      );
      expect(
        E2eeSentinelPresenter.undecryptableText,
        'Pesan tidak dapat dibaca',
      );
    });

    test('parseMediaPayload menolak semua sentinel E2EE', () {
      for (final sentinel in [
        GroupE2eeService.pendingKeySentinel,
        GroupE2eeService.unrecoverableCounterSentinel,
        GroupE2eeService.undecryptableSentinel,
        E2eeService.undecryptableSentinel,
      ]) {
        final msg = Message(
          id: 'img-$sentinel',
          roomId: 'g1',
          senderId: 'alice',
          content: sentinel,
          mediaUrl: 'https://example.supabase.co/storage/v1/object/chat-media/a.jpg',
          type: MessageType.image,
          isEncrypted: true,
          createdAt: DateTime.parse('2026-12-26T10:00:00Z'),
          updatedAt: DateTime.parse('2026-12-26T10:00:00Z'),
        );
        final parsed = parseMediaPayload(msg);
        expect(parsed.fileKeyB64, isEmpty);
        expect(parsed.caption, isEmpty);
        expect(parsed.kind, isNull);
        expect(parsed.albumId, isNull);
      }
    });

    test('negative cache terikat pada pasangan (url, key) dan pulih saat key berubah atau file lokal didaftarkan', () async {
      const url = 'https://example.supabase.co/storage/v1/object/chat-media/p.jpg';
      expect(
        hasFailedMediaInMemory(
          'm1',
          url: url,
          isEncrypted: true,
          fileKeyB64: GroupE2eeService.pendingKeySentinel,
        ),
        isTrue,
      );
      expect(
        hasFailedMediaInMemory(
          'm1',
          url: url,
          isEncrypted: true,
          fileKeyB64: '',
        ),
        isTrue,
      );
      expect(
        await getOrDecryptMedia(
          messageId: 'm1',
          url: url,
          isEncrypted: true,
          fileKeyB64: GroupE2eeService.undecryptableSentinel,
        ),
        isNull,
      );

      markFailedMediaForTesting('m2', url: url, fileKeyB64: 'bad-key');
      expect(
        hasFailedMediaInMemory(
          'm2',
          url: url,
          isEncrypted: true,
          fileKeyB64: 'bad-key',
        ),
        isTrue,
      );
      expect(
        hasFailedMediaInMemory(
          'm2',
          url: url,
          isEncrypted: true,
          fileKeyB64: 'fresh-valid-key',
        ),
        isFalse,
      );

      final tmp = File(
        '${Directory.systemTemp.path}/mekaar_neg_cache_test_${DateTime.now().microsecondsSinceEpoch}.bin',
      )..writeAsBytesSync([1, 2, 3]);
      try {
        registerLocalMedia('m2', tmp, url: url);
        expect(
          hasFailedMediaInMemory(
            'm2',
            url: url,
            isEncrypted: true,
            fileKeyB64: 'bad-key',
          ),
          isFalse,
        );
      } finally {
        if (tmp.existsSync()) tmp.deleteSync();
      }
    });

    testWidgets('ChatBubble menampilkan teks sentinel singkat untuk media image/video/voice/file tanpa spinner', (tester) async {
      final staleAt = DateTime.now().toUtc().subtract(const Duration(minutes: 10));
      final messages = [
        Message(
          id: 'm-img',
          roomId: 'g1',
          senderId: 'bob',
          content: GroupE2eeService.pendingKeySentinel,
          mediaUrl: 'https://example.supabase.co/storage/v1/object/chat-media/1.jpg',
          type: MessageType.image,
          isEncrypted: true,
          createdAt: staleAt,
          updatedAt: staleAt,
        ),
        Message(
          id: 'm-vid',
          roomId: 'g1',
          senderId: 'bob',
          content: GroupE2eeService.unrecoverableCounterSentinel,
          mediaUrl: 'https://example.supabase.co/storage/v1/object/chat-media/2.mp4',
          type: MessageType.video,
          isEncrypted: true,
          createdAt: staleAt,
          updatedAt: staleAt,
        ),
        Message(
          id: 'm-aud',
          roomId: 'g1',
          senderId: 'bob',
          content: GroupE2eeService.pendingKeySentinel,
          mediaUrl: 'https://example.supabase.co/storage/v1/object/chat-media/3.m4a',
          type: MessageType.voice,
          isEncrypted: true,
          createdAt: staleAt,
          updatedAt: staleAt,
        ),
        Message(
          id: 'm-doc',
          roomId: 'g1',
          senderId: 'bob',
          content: GroupE2eeService.undecryptableSentinel,
          mediaUrl: 'https://example.supabase.co/storage/v1/object/chat-media/4.pdf',
          type: MessageType.file,
          isEncrypted: true,
          createdAt: staleAt,
          updatedAt: staleAt,
        ),
      ];

      Message? requested;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    for (final m in messages)
                      ChatBubble(
                        message: m,
                        isMe: false,
                        onRequestResend: (target) => requested = target,
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.textContaining('[mekaar_'), findsNothing);
      expect(find.text('Pesan tidak dapat dipulihkan'), findsNWidgets(3));
      expect(find.text('Pesan tidak dapat dibaca'), findsOneWidget);
      expect(find.text('Minta kirim ulang'), findsNWidgets(3));

      await tester.tap(find.text('Minta kirim ulang').first);
      await tester.pump();
      expect(requested?.id, 'm-img');
    });

    testWidgets('ImageBubble tidak memutar spinner pada rebuild saat kegagalan ter-cache', (tester) async {
      const url = 'https://example.supabase.co/storage/v1/object/chat-media/fail.jpg';
      final msg = Message(
        id: 'm-fail-img',
        roomId: 'g1',
        senderId: 'bob',
        content: '{"key":"bad-key-value"}',
        mediaUrl: url,
        type: MessageType.image,
        isEncrypted: true,
        createdAt: DateTime.parse('2026-12-26T10:00:00Z'),
        updatedAt: DateTime.parse('2026-12-26T10:00:00Z'),
      );
      markFailedMediaForTesting('m-fail-img', url: url, fileKeyB64: 'bad-key-value');

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            roomScreenProtectionProvider('g1').overrideWith(
              (ref) => Stream.value(
                const RoomScreenProtection(
                  effective: false,
                  callerEnabled: false,
                  protectorCount: 0,
                  participantCount: 2,
                  lastChange: null,
                ),
              ),
            ),
            cloakedRoomIdsProvider.overrideWith((ref) => const <String>{}),
          ],
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: ImageBubble(
                message: msg,
                textColor: Colors.black,
                isSticker: false,
                isComic: false,
                isMe: false,
                borderRadius: BorderRadius.circular(16),
                isPureFrameless: true,
                isSelected: false,
                onViewOnceOpened: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(CircularProgressIndicator), findsNothing);
    });
  });
}
