import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/mecha_theme_tokens.dart';
import 'package:mekaar_chat/core/constants/pixel_theme_tokens.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/core/widgets/custom_app_bar.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_composer.dart';
import 'package:mekaar_chat/features/chat/widgets/document_send_preview_sheet.dart';
import 'package:mekaar_chat/features/chat/widgets/image_send_preview_sheet.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';

class _TestChatThemeNotifier extends ChatThemeNotifier {
  _TestChatThemeNotifier(ChatThemePreference initial) {
    state = AsyncValue.data(initial);
  }
}

Widget _wrap({
  required ChatThemePreference pref,
  required Brightness brightness,
  required Widget child,
}) {
  return ProviderScope(
    key: ValueKey((pref, brightness)),
    overrides: [
      chatThemeProvider.overrideWith((_) => _TestChatThemeNotifier(pref)),
    ],
    child: MaterialApp(
      theme: ThemeData(
        brightness: brightness,
        colorScheme: brightness == Brightness.dark
            ? const ColorScheme.dark()
            : const ColorScheme.light(),
      ),
      home: Scaffold(body: child),
    ),
  );
}

List<File> _allLibDartFiles() {
  return Directory('lib')
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'))
      .toList();
}

void main() {
  group('Pixel Theme Cozy Redesign & Reply Preview Tests', () {
    testWidgets('tema_pixel_cozy_tanpa_label_8bit', (tester) async {
      // 1. Grep SENT.8BIT & RECV.8BIT nol di lib/
      for (final file in _allLibDartFiles()) {
        final src = file.readAsStringSync();
        expect(
          src.contains('SENT.8BIT'),
          isFalse,
          reason: 'SENT.8BIT masih ditemukan di ${file.path}',
        );
        expect(
          src.contains('RECV.8BIT'),
          isFalse,
          reason: 'RECV.8BIT masih ditemukan di ${file.path}',
        );
      }

      // 2. Kontras tombol kirim plum di atas terracotta >= 4.5:1
      expect(
        MekaarColors.contrastRatio(
          PixelThemeTokens.plum,
          PixelThemeTokens.terracotta,
        ),
        greaterThanOrEqualTo(4.5),
      );

      for (final brightness in [Brightness.light, Brightness.dark]) {
        late ChatBubbleSpec outSpec;
        late ChatBubbleSpec inSpec;
        late ChatRoomThemeSpec roomSpec;

        await tester.pumpWidget(
          _wrap(
            pref: ChatThemePreference.pixel,
            brightness: brightness,
            child: Builder(
              builder: (context) {
                outSpec = ChatPresetResolver.getBubbleSpec(
                  ChatThemePreference.pixel,
                  context,
                  isMe: true,
                );
                inSpec = ChatPresetResolver.getBubbleSpec(
                  ChatThemePreference.pixel,
                  context,
                  isMe: false,
                );
                roomSpec = ChatPresetResolver.getRoomThemeSpec(
                  ChatThemePreference.pixel,
                  context,
                );
                return const SizedBox.shrink();
              },
            ),
          ),
        );

        expect(outSpec.headerWidget, isNull);
        expect(inSpec.headerWidget, isNull);
        expect(outSpec.backgroundColor, PixelThemeTokens.sage);
        expect(outSpec.textColor, PixelThemeTokens.plum);
        expect(
          MekaarColors.contrastRatio(
            outSpec.textColor,
            outSpec.backgroundColor,
          ),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          MekaarColors.contrastRatio(
            inSpec.textColor,
            inSpec.backgroundColor,
          ),
          greaterThanOrEqualTo(4.5),
        );
        expect(roomSpec.isPixel, isTrue);
        expect(roomSpec.primaryAccentColor, PixelThemeTokens.sage);
      }
    });

    testWidgets('paruh_voxel_keluar_kanan_bawah_masuk_kiri_atas', (
      tester,
    ) async {
      late ChatBubbleSpec outSpec;
      late ChatBubbleSpec inSpec;

      await tester.pumpWidget(
        _wrap(
          pref: ChatThemePreference.pixel,
          brightness: Brightness.dark,
          child: Builder(
            builder: (context) {
              outSpec = ChatPresetResolver.getBubbleSpec(
                ChatThemePreference.pixel,
                context,
                isMe: true,
              );
              inSpec = ChatPresetResolver.getBubbleSpec(
                ChatThemePreference.pixel,
                context,
                isMe: false,
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      const sz = Size(120, 60);
      final outPath = ThemedBubblePainter(
        spec: outSpec,
        isMe: true,
      ).buildUnifiedPath(sz);
      final inPath = ThemedBubblePainter(
        spec: inSpec,
        isMe: false,
      ).buildUnifiedPath(sz);

      // Keluar: kanan bawah terisi (119, 59), kanan atas stepped (119, 1) di luar
      expect(outPath.contains(const Offset(119, 59)), isTrue);
      expect(outPath.contains(const Offset(119, 1)), isFalse);
      // Masuk: kiri atas terisi (1, 1), kiri bawah stepped (1, 59) di luar
      expect(inPath.contains(const Offset(1, 1)), isTrue);
      expect(inPath.contains(const Offset(1, 59)), isFalse);
    });

    testWidgets('header_pixel_satu_sisi', (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        await tester.pumpWidget(
          _wrap(
            pref: ChatThemePreference.pixel,
            brightness: brightness,
            child: const CustomAppBar(
              isMaterialHeader: true,
              isPixel: true,
              title: 'Salma',
              avatarInitial: 'S',
              subtitle: 'Online',
            ),
          ),
        );
        await tester.pump();

        expect(find.byKey(const Key('pixel_header_edge')), findsOneWidget);
        expect(find.byKey(const Key('pixel_avatar_frame')), findsOneWidget);
        expect(find.byKey(const Key('mecha_header_polyline')), findsNothing);
      }
    });

    testWidgets('pratinjau_balasan_mengikuti_preset', (tester) async {
      final replyMsg = Message(
        id: 'm-reply',
        roomId: 'r-1',
        senderId: 'u-other',
        content: 'Halo dunia',
        type: MessageType.text,
        createdAt: DateTime.utc(2026, 12, 18),
        updatedAt: DateTime.utc(2026, 12, 18),
      );
      final controller = TextEditingController();
      addTearDown(controller.dispose);

      for (final entry in [
        (ChatThemePreference.pixel, 'pixel_reply_preview'),
        (ChatThemePreference.comic, 'comic_reply_preview'),
        (ChatThemePreference.mecha, 'mecha_reply_preview'),
      ]) {
        final pref = entry.$1;
        final expectedKey = entry.$2;
        await tester.pumpWidget(
          _wrap(
            pref: pref,
            brightness: Brightness.dark,
            child: Builder(
              builder: (context) => ChatComposer(
                controller: controller,
                replyMessage: replyMsg,
                replySenderName: 'Salma',
                roomThemeSpec: ChatPresetResolver.getRoomThemeSpec(
                  pref,
                  context,
                ),
                onSend: () {},
                onCancelReply: () {},
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byKey(ValueKey(expectedKey)), findsOneWidget);
      }

      // Default tidak memakai frame preset khusus
      await tester.pumpWidget(
        _wrap(
          pref: const ChatThemePreference(),
          brightness: Brightness.light,
          child: Builder(
            builder: (context) => ChatComposer(
              controller: controller,
              replyMessage: replyMsg,
              replySenderName: 'Salma',
              roomThemeSpec: ChatPresetResolver.getRoomThemeSpec(
                const ChatThemePreference(),
                context,
              ),
              onSend: () {},
              onCancelReply: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('pixel_reply_preview')), findsNothing);
      expect(find.byKey(const ValueKey('comic_reply_preview')), findsNothing);
      expect(find.byKey(const ValueKey('mecha_reply_preview')), findsNothing);
    });

    testWidgets('aksen_kutipan_mengikuti_preset_bukan_biru', (tester) async {
      final quotedMsg = Message(
        id: 'm-1',
        roomId: 'r-1',
        senderId: 'u-other',
        content: 'Pesan asli',
        type: MessageType.text,
        createdAt: DateTime.utc(2026, 12, 18),
        updatedAt: DateTime.utc(2026, 12, 18),
      );
      final msgWithReply = Message(
        id: 'm-2',
        roomId: 'r-1',
        senderId: 'u-me',
        content: 'Balasan',
        type: MessageType.text,
        replyToId: 'm-1',
        createdAt: DateTime.utc(2026, 12, 18),
        updatedAt: DateTime.utc(2026, 12, 18),
      );

      for (final entry in [
        (ChatThemePreference.pixel, PixelThemeTokens.sage),
        (ChatThemePreference.mecha, MechaThemeTokens.redAccent),
      ]) {
        await tester.pumpWidget(
          _wrap(
            pref: entry.$1,
            brightness: Brightness.dark,
            child: ChatBubble(
              message: msgWithReply,
              isMe: true,
              replyToMessage: quotedMsg,
              replyToSenderName: 'Salma',
            ),
          ),
        );
        await tester.pump();

        final containers = tester.widgetList<Container>(find.byType(Container));
        final hasExpectedQuoteBorder = containers.any((c) {
          final dec = c.decoration;
          if (dec is BoxDecoration && dec.border is Border) {
            final b = dec.border! as Border;
            return b.left.color == entry.$2 && b.left.width == 3;
          }
          return false;
        });
        expect(hasExpectedQuoteBorder, isTrue);
      }
    });

    testWidgets('banner_kutipan_pratinjau_kirim_mengikuti_preset', (
      tester,
    ) async {
      final replyMsg = Message(
        id: 'm-1',
        roomId: 'r-1',
        senderId: 'u-other',
        content: 'Isi balasan',
        type: MessageType.text,
        createdAt: DateTime.utc(2026, 12, 18),
        updatedAt: DateTime.utc(2026, 12, 18),
      );

      for (final entry in [
        (
          ChatThemePreference.pixel,
          'pixel_media_reply_banner',
          'pixel_doc_reply_banner',
        ),
        (
          ChatThemePreference.comic,
          'comic_media_reply_banner',
          'comic_doc_reply_banner',
        ),
        (
          ChatThemePreference.mecha,
          'mecha_media_reply_banner',
          'mecha_doc_reply_banner',
        ),
      ]) {
        await tester.pumpWidget(
          _wrap(
            pref: entry.$1,
            brightness: Brightness.dark,
            child: Builder(
              builder: (context) => ImageSendPreviewSheet(
                imageFile: File('test_dummy.png'),
                replyMessage: replyMsg,
                roomThemeSpec: ChatPresetResolver.getRoomThemeSpec(
                  entry.$1,
                  context,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byKey(ValueKey(entry.$2)), findsOneWidget);

        await tester.pumpWidget(
          _wrap(
            pref: entry.$1,
            brightness: Brightness.dark,
            child: Builder(
              builder: (context) => DocumentSendPreviewSheet(
                file: File('test_dummy.pdf'),
                fileName: 'berkas.pdf',
                fileSize: 1024,
                replyMessage: replyMsg,
                roomThemeSpec: ChatPresetResolver.getRoomThemeSpec(
                  entry.$1,
                  context,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byKey(ValueKey(entry.$3)), findsOneWidget);
      }
    });

    testWidgets('nama_pengirim_grup_aksen_preset', (tester) async {
      final groupMsg = Message(
        id: 'm-grp',
        roomId: 'r-grp',
        senderId: 'u-salma',
        content: 'Halo grup',
        type: MessageType.text,
        createdAt: DateTime.utc(2026, 12, 18),
        updatedAt: DateTime.utc(2026, 12, 18),
      );

      for (final entry in [
        (ChatThemePreference.pixel, PixelThemeTokens.sage),
        (ChatThemePreference.mecha, MechaThemeTokens.redAccent),
      ]) {
        await tester.pumpWidget(
          _wrap(
            pref: entry.$1,
            brightness: Brightness.dark,
            child: ChatBubble(
              message: groupMsg,
              isMe: false,
              senderName: 'Salma',
            ),
          ),
        );
        await tester.pump();

        final senderText = tester.widget<Text>(find.text('Salma'));
        expect(senderText.style?.color, entry.$2);
      }
    });

    testWidgets('bubble_terhapus_bentuk_preset', (tester) async {
      final deletedMsg = Message(
        id: 'm-del',
        roomId: 'r-1',
        senderId: 'u-me',
        content: '',
        type: MessageType.text,
        isDeleted: true,
        createdAt: DateTime.utc(2026, 12, 18),
        updatedAt: DateTime.utc(2026, 12, 18),
      );

      for (final entry in [
        (
          ChatThemePreference.pixel,
          BubbleShapeType.pixelSteppedVoxel,
          BubbleTailType.pixelVoxelBottom,
        ),
        (
          ChatThemePreference.mecha,
          BubbleShapeType.mechaChamfered,
          BubbleTailType.mechaChamfer,
        ),
        (
          ChatThemePreference.comic,
          BubbleShapeType.comicBox,
          BubbleTailType.comicBeakBottom,
        ),
      ]) {
        await tester.pumpWidget(
          _wrap(
            pref: entry.$1,
            brightness: Brightness.dark,
            child: ChatBubble(message: deletedMsg, isMe: true),
          ),
        );
        await tester.pump();

        final container = tester.widget<ThemedBubbleContainer>(
          find.byType(ThemedBubbleContainer),
        );
        expect(container.spec.shapeType, entry.$2);
        expect(container.spec.tailType, entry.$3);
      }
    });
  });
}
