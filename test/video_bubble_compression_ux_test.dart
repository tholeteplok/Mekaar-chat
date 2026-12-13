import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/bubbles/video_bubble.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/services/media_upload_service.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:solar_icons/solar_icons.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('UX Kompresi & Menyiapkan VideoBubble', () {
    testWidgets(
      'Bubble gelap menampilkan spinner + label Mengompresi… -> Mengirim… saat isSending dan non-tappable',
      (tester) async {
        const roomId = 'room-ux-1';
        const tempId = 'temp_media_1';
        var openCalled = 0;

        final container = ProviderContainer();
        addTearDown(container.dispose);

        container.read(activeMediaUploadsProvider(roomId).notifier).addUpload(
              ActiveMediaUpload(
                tempId: tempId,
                fileName: 'clip.mp4',
                type: MessageType.video,
                cancelToken: MediaUploadCancelToken(),
                statusLabel: 'Mengompresi…',
              ),
            );

        final msg = Message(
          id: tempId,
          roomId: roomId,
          senderId: 'me',
          type: MessageType.video,
          content: '',
          createdAt: DateTime.now().toUtc(),
          updatedAt: DateTime.now().toUtc(),
          isSending: true,
        );

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: Scaffold(
                body: Center(
                  child: VideoBubble(
                    message: msg,
                    textColor: Colors.white,
                    onOpenVideo: () async => openCalled++,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        expect(find.text('Mengompresi…'), findsOneWidget);
        expect(find.byIcon(SolarIconsBold.play), findsNothing);

        // Tap saat sedang kompresi tidak membuka pemutar
        await tester.tap(find.byType(VideoBubble));
        await tester.pump();
        expect(openCalled, 0);

        // Transisi fase ke Mengirim…
        container
            .read(activeMediaUploadsProvider(roomId).notifier)
            .updateStatus(tempId, 'Mengirim…');
        await tester.pump();
        expect(find.text('Mengirim…'), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);

        // Pastikan timer autoDispose / animasi selesai sebelum teardown
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
      },
    );

    testWidgets(
      'Saat mengunduh/mendekripsi (_isDownloading), bubble menampilkan spinner + label Menyiapkan…',
      (tester) async {
        final completer = Completer<File?>();
        final msg = Message(
          id: 'msg-dl-1',
          roomId: 'room-ux-2',
          senderId: 'peer',
          type: MessageType.video,
          content: '',
          mediaUrl: 'https://example.com/v.enc',
          createdAt: DateTime.now().toUtc(),
          updatedAt: DateTime.now().toUtc(),
          isSending: false,
        );

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: Center(
                  child: VideoBubble(
                    message: msg,
                    textColor: Colors.white,
                    mediaDownloaderOverride: () => completer.future,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.byIcon(SolarIconsBold.play), findsOneWidget);

        await tester.tap(find.byType(VideoBubble));
        await tester.pump();

        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        expect(find.text('Menyiapkan…'), findsOneWidget);
        expect(find.byIcon(SolarIconsBold.play), findsNothing);

        completer.complete(null);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      },
    );

    test('Struktural: ChatComposer tidak memakai garis mendatar untuk kompresi video & ChatMediaHandler menandai Mengompresi…', () {
      final composerSrc =
          File('lib/features/chat/widgets/chat_composer.dart').readAsStringSync();
      expect(composerSrc.contains("'Mengompresi video...'"), isFalse);

      final handlerSrc =
          File('lib/features/chat/handlers/chat_media_handler.dart').readAsStringSync();
      expect(handlerSrc.contains("statusLabel: 'Mengompresi…'"), isTrue);
      expect(handlerSrc.contains("updateStatus(tempId, 'Mengirim…')"), isTrue);
    });
  });
}
