import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/core/widgets/comic_theme_widgets.dart';
import 'package:mekaar_chat/core/widgets/mekaar_expanded_hit_target.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final fixedTs = DateTime.parse('2026-12-27T10:00:00Z');

  Message buildMsg({
    String id = 'm-1',
    String content = 'Halo dunia yang cukup panjang agar mengisi bubble grup',
    MessageType type = MessageType.text,
    String? replyToId,
    String? mediaUrl,
    Map<String, List<String>> reactions = const {},
  }) {
    return Message(
      id: id,
      roomId: 'grp-1',
      senderId: 'user-bo',
      content: content,
      type: type,
      replyToId: replyToId,
      mediaUrl: mediaUrl,
      reactions: reactions,
      createdAt: fixedTs,
      updatedAt: fixedTs,
    );
  }

  Widget wrapBubble(
    Widget child, {
    ChatThemePreference pref = ChatThemePreference.mekaar,
    Key? scopeKey,
  }) {
    SharedPreferences.setMockInitialValues({
      'mekaar_chat_theme_pref': jsonEncode(pref.toJson()),
    });
    return ProviderScope(
      key: scopeKey,
      child: MaterialApp(
        theme: MekaarTheme.lightTheme(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: child,
          ),
        ),
      ),
    );
  }

  group('bubble_grup_kompak_target_nama_48dp', () {
    testWidgets(
      'standar/preset: tinggi identik dengan/tanpa onSenderTap, nama pendek & panjang >= 48dp',
      (tester) async {
        final msg = buildMsg(
          content: 'Pesan biasa yang panjang\nBaris kedua untuk area ketuk',
        );

        await tester.pumpWidget(
          wrapBubble(
            ChatBubble(
              message: msg,
              isMe: false,
              senderName: 'Bo',
              animateEntrance: false,
            ),
            scopeKey: const ValueKey('std_no_tap'),
          ),
        );
        await tester.pumpAndSettle();
        final heightNoTap = tester.getSize(find.byType(ChatBubble)).height;
        expect(
          find.bySemanticsLabel('Lihat profil Bo'),
          findsNothing,
        );

        var taps = 0;
        await tester.pumpWidget(
          wrapBubble(
            ChatBubble(
              message: msg,
              isMe: false,
              senderName: 'Bo',
              onSenderTap: () => taps++,
              animateEntrance: false,
            ),
            scopeKey: const ValueKey('std_with_tap'),
          ),
        );
        await tester.pumpAndSettle();
        final heightWithTap = tester.getSize(find.byType(ChatBubble)).height;
        expect(heightWithTap, equals(heightNoTap));

        final targetFinder = find.ancestor(
          of: find.text('Bo'),
          matching: find.byType(MekaarExpandedHitTarget),
        );
        final renderObj =
            tester.renderObject<RenderExpandedHitTarget>(targetFinder);
        expect(renderObj.effectiveHitSize.width, greaterThanOrEqualTo(48.0));
        expect(renderObj.effectiveHitSize.height, greaterThanOrEqualTo(48.0));

        // Nama pendek: ketukan 40dp kanan & 40dp bawah dari kiri-atas baris nama
        final topLeft = tester.getTopLeft(targetFinder);
        await tester.tapAt(topLeft + const Offset(40, 40));
        await tester.pump();
        expect(taps, equals(1));

        // Nama panjang mengikuti lebar teksnya
        var longTaps = 0;
        const longName = 'Aleksander Panjang Sekali';
        await tester.pumpWidget(
          wrapBubble(
            ChatBubble(
              message: msg,
              isMe: false,
              senderName: longName,
              onSenderTap: () => longTaps++,
              animateEntrance: false,
            ),
            scopeKey: const ValueKey('std_long_name'),
          ),
        );
        await tester.pumpAndSettle();
        final longFinder = find.ancestor(
          of: find.text(longName),
          matching: find.byType(MekaarExpandedHitTarget),
        );
        final longBox = tester.renderObject<RenderExpandedHitTarget>(longFinder);
        expect(longBox.effectiveHitSize.width, equals(longBox.size.width));
        expect(longBox.size.width, greaterThan(48.0));
        final longTopRight = tester.getTopRight(longFinder);
        await tester.tapAt(longTopRight + const Offset(-6, 40));
        await tester.pump();
        expect(longTaps, equals(1));
      },
    );

    testWidgets(
      'frameless emoji & gambar: tinggi kompak identik, area 40dp di bawah membuka profil pada emoji tapi gambar menang pada media',
      (tester) async {
        final emojiMsg = buildMsg(id: 'm-emoji', content: '😀');

        await tester.pumpWidget(
          wrapBubble(
            ChatBubble(
              message: emojiMsg,
              isMe: false,
              senderName: 'Bo',
              animateEntrance: false,
            ),
            scopeKey: const ValueKey('fl_emoji_no_tap'),
          ),
        );
        await tester.pumpAndSettle();
        final emojiHeightNoTap = tester.getSize(find.byType(ChatBubble)).height;

        var emojiTaps = 0;
        await tester.pumpWidget(
          wrapBubble(
            ChatBubble(
              message: emojiMsg,
              isMe: false,
              senderName: 'Bo',
              onSenderTap: () => emojiTaps++,
              animateEntrance: false,
            ),
            scopeKey: const ValueKey('fl_emoji_with_tap'),
          ),
        );
        await tester.pumpAndSettle();
        final emojiHeightWithTap = tester.getSize(find.byType(ChatBubble)).height;
        expect(emojiHeightWithTap, equals(emojiHeightNoTap));

        final emojiTarget = find.ancestor(
          of: find.text('Bo'),
          matching: find.byType(MekaarExpandedHitTarget),
        );
        final emojiTopLeft = tester.getTopLeft(emojiTarget);
        await tester.tapAt(emojiTopLeft + const Offset(10, 40));
        await tester.pump();
        expect(emojiTaps, equals(1));

        // Frameless gambar: ketukan di zona gambar yang tertimpa 40dp tidak boleh membuka profil
        final tmpDir = Directory.systemTemp.createTempSync('mekaar_fl_img_');
        addTearDown(() {
          if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
        });
        const pngBytes = <int>[
          0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
          0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
          0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
          0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
          0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
          0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
          0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
          0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
          0x42, 0x60, 0x82,
        ];
        final sampleImg = File('${tmpDir.path}/sample.png')
          ..writeAsBytesSync(pngBytes);
        setDecryptedMemoryCacheForTesting('m-fl-img', sampleImg);

        final imgMsg = buildMsg(
          id: 'm-fl-img',
          type: MessageType.image,
          content: '',
          mediaUrl: 'https://example.supabase.co/storage/v1/object/public/chat-media/blobs/fl.bin',
        );
        var imgSenderTaps = 0;
        await tester.pumpWidget(
          wrapBubble(
            ChatBubble(
              message: imgMsg,
              isMe: false,
              senderName: 'Bo',
              onSenderTap: () => imgSenderTaps++,
              animateEntrance: false,
            ),
            scopeKey: const ValueKey('fl_img_with_tap'),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final imgSenderTarget = find.ancestor(
          of: find.text('Bo'),
          matching: find.byType(MekaarExpandedHitTarget),
        );
        final imgSenderTopLeft = tester.getTopLeft(imgSenderTarget);
        await tester.tapAt(imgSenderTopLeft + const Offset(20, 40));
        await tester.pump();
        expect(imgSenderTaps, equals(0));
      },
    );

    testWidgets(
      'komik (ComicNameplate): tinggi identik dengan/tanpa onSenderTap dan area 40dp di bawah membuka profil',
      (tester) async {
        final semHandle = tester.ensureSemantics();
        try {
        final msg = buildMsg(
          id: 'm-comic',
          content: 'Pesan komik baris satu\nBaris dua cukup panjang',
        );

        await tester.pumpWidget(
          wrapBubble(
            ChatBubble(
              message: msg,
              isMe: false,
              senderName: 'Bo',
              animateEntrance: false,
            ),
            pref: ChatThemePreference.comic,
            scopeKey: const ValueKey('comic_no_tap'),
          ),
        );
        await tester.pumpAndSettle();
        final comicHeightNoTap = tester.getSize(find.byType(ChatBubble)).height;
        expect(find.byType(ComicNameplate), findsOneWidget);
        expect(find.bySemanticsLabel('Lihat profil Bo'), findsNothing);

        var comicTaps = 0;
        await tester.pumpWidget(
          wrapBubble(
            ChatBubble(
              message: msg,
              isMe: false,
              senderName: 'Bo',
              onSenderTap: () => comicTaps++,
              animateEntrance: false,
            ),
            pref: ChatThemePreference.comic,
            scopeKey: const ValueKey('comic_with_tap'),
          ),
        );
        await tester.pumpAndSettle();
        final comicHeightWithTap = tester.getSize(find.byType(ChatBubble)).height;
        expect(comicHeightWithTap, equals(comicHeightNoTap));
        expect(
          tester.getSemantics(find.byType(ComicNameplate)).label,
          contains('Lihat profil Bo'),
        );
        expect(
          tester
              .getSemantics(find.byType(ComicNameplate))
              .flagsCollection
              .isButton,
          isTrue,
        );

        final nameplateTarget = find.ancestor(
          of: find.text('BO'),
          matching: find.byType(MekaarExpandedHitTarget),
        );
        final topLeft = tester.getTopLeft(nameplateTarget);
        await tester.tapAt(topLeft + const Offset(12, 40));
        await tester.pump();
        expect(comicTaps, equals(1));
        } finally {
          semHandle.dispose();
        }
      },
    );
  });

  group('interleaving_zona_perluasan_nama_pengirim', () {
    testWidgets(
      'mode seleksi, long-press, dan double-tap di zona 40dp tetap bekerja dan tidak membuka profil',
      (tester) async {
        final msg = buildMsg(
          id: 'm-inter',
          content: 'Teks biasa dua baris\nBaris kedua untuk uji gestur',
        );

        var senderTaps = 0;
        var selectionTaps = 0;
        var longPresses = 0;
        String? reactedEmoji;

        // 1. Mode seleksi: ketukan di zona perluasan memilih bubble, bukan membuka profil
        await tester.pumpWidget(
          wrapBubble(
            ChatBubble(
              message: msg,
              isMe: false,
              senderName: 'Bo',
              isSelectionMode: true,
              onSelectionTap: () => selectionTaps++,
              onSelectionLongPress: () => longPresses++,
              onSenderTap: () => senderTaps++,
              onReact: (_, emoji) => reactedEmoji = emoji,
              animateEntrance: false,
            ),
            scopeKey: const ValueKey('inter_sel'),
          ),
        );
        await tester.pumpAndSettle();
        final selTopLeft = tester.getTopLeft(find.text('Bo'));
        await tester.tapAt(selTopLeft + const Offset(12, 40));
        await tester.pump();
        expect(selectionTaps, equals(1));
        expect(senderTaps, equals(0));

        // 2. Normal mode: long-press & double-tap di zona perluasan
        await tester.pumpWidget(
          wrapBubble(
            ChatBubble(
              message: msg,
              isMe: false,
              senderName: 'Bo',
              isSelectionMode: false,
              onSelectionLongPress: () => longPresses++,
              onSenderTap: () => senderTaps++,
              onReact: (_, emoji) => reactedEmoji = emoji,
              animateEntrance: false,
            ),
            scopeKey: const ValueKey('inter_gestures'),
          ),
        );
        await tester.pumpAndSettle();
        final topLeft = tester.getTopLeft(find.text('Bo'));
        await tester.longPressAt(topLeft + const Offset(12, 40));
        await tester.pumpAndSettle();
        expect(longPresses, equals(1));
        expect(senderTaps, equals(0));

        await tester.tapAt(topLeft + const Offset(12, 40));
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(topLeft + const Offset(12, 40));
        await tester.pump(const Duration(milliseconds: 500));
        expect(reactedEmoji, equals('❤️'));
        expect(senderTaps, equals(0));
      },
    );

    testWidgets(
      'kontrol interaktif di zona 40dp (kutipan balasan & tautan) menang atas nama pengirim',
      (tester) async {
        // 1. Kutipan balasan
        final target = buildMsg(id: 'm-orig', content: 'Pesan asli yang dibalas');
        final replyMsg = buildMsg(
          id: 'm-reply',
          replyToId: 'm-orig',
          content: 'Siap setuju',
        );
        var senderTaps = 0;
        var replyTaps = 0;

        await tester.pumpWidget(
          wrapBubble(
            ChatBubble(
              message: replyMsg,
              replyToMessage: target,
              replyToSenderName: 'Rina',
              isMe: false,
              senderName: 'Bo',
              onSenderTap: () => senderTaps++,
              onReplyTap: (_) => replyTaps++,
              animateEntrance: false,
            ),
            scopeKey: const ValueKey('inter_reply'),
          ),
        );
        await tester.pumpAndSettle();
        final senderTopLeft = tester.getTopLeft(find.text('Bo'));
        await tester.tapAt(senderTopLeft + const Offset(20, 40));
        await tester.pump();
        expect(replyTaps, equals(1));
        expect(senderTaps, equals(0));

        // 2. Tautan URL di dalam teks
        final linkMsg = buildMsg(
          id: 'm-link',
          content: 'https://example.com/aman-sekali',
        );
        var linkSenderTaps = 0;
        await tester.pumpWidget(
          wrapBubble(
            ChatBubble(
              message: linkMsg,
              isMe: false,
              senderName: 'Bo',
              onSenderTap: () => linkSenderTaps++,
              animateEntrance: false,
            ),
            scopeKey: const ValueKey('inter_link'),
          ),
        );
        await tester.pumpAndSettle();
        final linkSenderTopLeft = tester.getTopLeft(find.text('Bo'));
        // Ketuk tepat di atas teks tautan (masih di dalam zona 48dp nama pengirim)
        await tester.tapAt(linkSenderTopLeft + const Offset(24, 34));
        await tester.pumpAndSettle();
        expect(find.text('Buka Tautan Eksternal'), findsOneWidget);
        expect(linkSenderTaps, equals(0));
      },
    );
  });
}
