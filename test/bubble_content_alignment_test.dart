import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/core/widgets/mekaar_link_text.dart';
import 'package:mekaar_chat/data/models/call_model.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/features/chat/widgets/call_history_bubble.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';

class _TestChatThemeNotifier extends ChatThemeNotifier {
  _TestChatThemeNotifier(ChatThemePreference initial) {
    state = AsyncValue.data(initial);
  }
}

Widget _wrap({
  required ChatThemePreference pref,
  required Widget child,
}) {
  return ProviderScope(
    key: ValueKey(pref),
    overrides: [
      chatThemeProvider.overrideWith((_) => _TestChatThemeNotifier(pref)),
    ],
    child: MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(body: SingleChildScrollView(child: child)),
    ),
  );
}

void main() {
  testWidgets('isi_bubble_masuk_kiri_keluar_kanan', (tester) async {
    final presets = <ChatThemePreference>[
      const ChatThemePreference(),
      ChatThemePreference.pixel,
      ChatThemePreference.comic,
      ChatThemePreference.mecha,
    ];

    final now = DateTime.utc(2026, 12, 18, 8, 30);

    for (final pref in presets) {
      for (final isMe in [false, true]) {
        final expectedCross =
            isMe ? CrossAxisAlignment.end : CrossAxisAlignment.start;
        final expectedMain =
            isMe ? MainAxisAlignment.end : MainAxisAlignment.start;
        final expectedTextAlign = isMe ? TextAlign.right : TextAlign.left;

        // 1. Teks multi-baris + meta waktu & centang
        final textMsg = Message(
          id: 'msg-text-$isMe',
          roomId: 'room-1',
          senderId: isMe ? 'me' : 'other',
          content: 'Baris pertama pesan panjang sekali untuk uji perataan\nBaris kedua pendek',
          type: MessageType.text,
          createdAt: now,
          updatedAt: now,
        );

        await tester.pumpWidget(
          _wrap(
            pref: pref,
            child: ChatBubble(message: textMsg, isMe: isMe),
          ),
        );
        await tester.pump();

        final linkText = tester.widget<MekaarLinkText>(
          find.byType(MekaarLinkText),
        );
        expect(linkText.textAlign, expectedTextAlign);

        final innerColumns = tester.widgetList<Column>(
          find.descendant(
            of: find.byType(ThemedBubbleContainer),
            matching: find.byType(Column),
          ),
        );
        expect(
          innerColumns.every((c) => c.crossAxisAlignment == expectedCross),
          isTrue,
        );

        final metaTimeFinder = find.textContaining(':');
        expect(metaTimeFinder, findsOneWidget);
        final metaRow = tester.widget<Row>(
          find.ancestor(of: metaTimeFinder, matching: find.byType(Row)).first,
        );
        expect(metaRow.mainAxisAlignment, expectedMain);

        // 2. Caption media pada MediaAlbumBubble
        final imgMsg1 = Message(
          id: 'msg-img-1-$isMe',
          roomId: 'room-1',
          senderId: isMe ? 'me' : 'other',
          content: '{"url":"https://example.com/foto1.jpg","caption":"Caption media panjang\\nBaris kedua caption"}',
          type: MessageType.image,
          createdAt: now,
          updatedAt: now,
        );
        final imgMsg2 = Message(
          id: 'msg-img-2-$isMe',
          roomId: 'room-1',
          senderId: isMe ? 'me' : 'other',
          content: '{"url":"https://example.com/foto2.jpg","caption":"Caption media panjang\\nBaris kedua caption"}',
          type: MessageType.image,
          createdAt: now,
          updatedAt: now,
        );
        await tester.pumpWidget(
          _wrap(
            pref: pref,
            child: MediaAlbumBubble(
              messages: [imgMsg1, imgMsg2],
              isMe: isMe,
            ),
          ),
        );
        await tester.pump();

        final captionText = tester.widget<Text>(
          find.text('Caption media panjang\nBaris kedua caption'),
        );
        expect(captionText.textAlign, expectedTextAlign);

        final albumColumns = tester.widgetList<Column>(
          find.descendant(
            of: find.byType(MediaAlbumBubble),
            matching: find.byType(Column),
          ),
        );
        expect(
          albumColumns.every((c) => c.crossAxisAlignment == expectedCross),
          isTrue,
        );

        // 3. Pesan terhapus
        final deletedMsg = Message(
          id: 'msg-del-$isMe',
          roomId: 'room-1',
          senderId: isMe ? 'me' : 'other',
          content: '',
          type: MessageType.text,
          isDeleted: true,
          createdAt: now,
          updatedAt: now,
        );
        await tester.pumpWidget(
          _wrap(
            pref: pref,
            child: ChatBubble(message: deletedMsg, isMe: isMe),
          ),
        );
        await tester.pump();

        final delColumns = tester.widgetList<Column>(
          find.descendant(
            of: find.byType(ThemedBubbleContainer),
            matching: find.byType(Column),
          ),
        );
        expect(
          delColumns.every((c) => c.crossAxisAlignment == expectedCross),
          isTrue,
        );

        // 4. Kartu panggilan
        final call = CallModel(
          id: 'call-$isMe',
          roomId: 'room-1',
          callerId: isMe ? 'me' : 'other',
          receiverId: isMe ? 'other' : 'me',
          callType: 'voice',
          status: 'ended',
          durationSeconds: 30,
          createdAt: now,
          updatedAt: now,
        );
        await tester.pumpWidget(
          _wrap(
            pref: pref,
            child: CallHistoryBubble(call: call, isMe: isMe),
          ),
        );
        await tester.pump();

        final callColumn = tester.widget<Column>(
          find.descendant(
            of: find.byType(ThemedBubbleContainer),
            matching: find.byType(Column),
          ).first,
        );
        expect(callColumn.crossAxisAlignment, expectedCross);
      }
    }
  });
}
