import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/widgets/bubbles/file_bubble_card.dart';
import 'package:mekaar_chat/core/widgets/bubbles/image_bubble.dart';
import 'package:mekaar_chat/core/widgets/bubbles/media_sending_overlay.dart';
import 'package:mekaar_chat/data/models/message_model.dart';

void main() {
  group('Tugas 1 — Samakan kirim foto & berkas dengan video', () {
    testWidgets('MediaSendingOverlay merender lingkaran gelap, spinner, dan label status', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.lightTheme(),
          home: const Scaffold(
            body: Center(
              child: MediaSendingOverlay(statusText: 'Mengirim foto...'),
            ),
          ),
        ),
      );
      expect(find.byKey(const Key('media_sending_overlay')), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('Mengirim foto...'), findsOneWidget);
    });

    testWidgets('Regresi: ImageBubble isSending menampilkan MediaSendingOverlay & Semantics kirim', (tester) async {
      final msg = Message(
        id: 'img-sending-1',
        roomId: 'room-1',
        senderId: 'me',
        content: 'foto',
        mediaUrl: 'https://example.com/missing.enc',
        type: MessageType.image,
        createdAt: DateTime.utc(2026, 12, 15, 7, 0),
        updatedAt: DateTime.utc(2026, 12, 15, 7, 0),
        isSending: true,
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: ImageBubble(
                message: msg,
                isMe: true,
                textColor: Colors.white,
                onViewOnceOpened: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(MediaSendingOverlay), findsOneWidget);
      expect(find.text('Mengirim foto...'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
    });

    testWidgets('Regresi: FileBubbleCard isSending menampilkan MediaSendingOverlay & Semantics kirim', (tester) async {
      final msg = Message(
        id: 'file-sending-1',
        roomId: 'room-1',
        senderId: 'me',
        content: '{"file_name":"dokumen.pdf","file_size":20480}',
        mediaUrl: 'https://example.com/doc.enc',
        type: MessageType.file,
        createdAt: DateTime.utc(2026, 12, 15, 7, 0),
        updatedAt: DateTime.utc(2026, 12, 15, 7, 0),
        isSending: true,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.lightTheme(),
          home: Scaffold(
            body: FileBubbleCard(
              message: msg,
              isMe: true,
              textColor: Colors.white,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(MediaSendingOverlay), findsOneWidget);
      expect(find.text('Mengirim berkas...'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
    });

    test('Struktural: kirim foto tidak memakai LinearProgressIndicator di jalur unggah dan 4 bubble memakai MediaSendingOverlay', () {
      final composerSrc =
          File('lib/features/chat/widgets/chat_composer.dart').readAsStringSync();
      final matches = RegExp(r'LinearProgressIndicator')
          .allMatches(composerSrc)
          .length;
      // Hanya tersisa pada unduhan pack emoji & pratinjau voice note (2 tempat), 0 pada _isUploading
      expect(matches, 2);
      expect(
        composerSrc.contains("Key('composer_upload_status_chip')"),
        isTrue,
      );

      for (final path in const [
        'lib/core/widgets/bubbles/video_bubble.dart',
        'lib/core/widgets/bubbles/image_bubble.dart',
        'lib/core/widgets/bubbles/media_album_bubble.dart',
        'lib/core/widgets/bubbles/file_bubble_card.dart',
      ]) {
        expect(
          File(path).readAsStringSync(),
          contains('MediaSendingOverlay'),
          reason: '$path wajib menggunakan MediaSendingOverlay',
        );
      }
    });
  });
}
