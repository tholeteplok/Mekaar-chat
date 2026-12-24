import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/widgets/avatar.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_app_bar.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_message_list_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Group Chat Bubble Avatar & Layout Tests', () {
    testWidgets('Tampilkan avatar pengirim pada pesan masuk grup', (tester) async {
      final msg = Message(
        id: 'msg_group_1',
        roomId: 'room_group',
        senderId: 'member_alice',
        content: 'Halo semuanya!',
        type: MessageType.text,
        createdAt: DateTime.utc(2026, 11, 13, 10, 0),
        updatedAt: DateTime.utc(2026, 11, 13, 10, 0),
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: msg,
                isMe: false,
                senderName: 'Alice',
                senderAvatarUrl: null,
                showSenderAvatar: true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Memastikan Avatar ditampilkan
      final avatarFinder = find.byType(Avatar);
      expect(avatarFinder, findsOneWidget);

      final avatarWidget = tester.widget<Avatar>(avatarFinder);
      expect(avatarWidget.size, 38.0);
      expect(avatarWidget.initial, 'A');

      // Teks pesan dan pengirim
      expect(find.text('Halo semuanya!'), findsOneWidget);
      expect(find.text('Alice'), findsOneWidget);
    });

    testWidgets('Jangan tampilkan avatar untuk pesan keluar (isMe: true)', (tester) async {
      final msg = Message(
        id: 'msg_group_2',
        roomId: 'room_group',
        senderId: 'current_user',
        content: 'Pesan saya sendiri',
        type: MessageType.text,
        createdAt: DateTime.utc(2026, 11, 13, 10, 1),
        updatedAt: DateTime.utc(2026, 11, 13, 10, 1),
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: msg,
                isMe: true,
                senderName: 'Saya',
                senderAvatarUrl: 'https://example.com/me.png',
                showSenderAvatar: true, // Akan diabaikan karena isMe == true
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(Avatar), findsNothing);
      expect(find.text('Pesan saya sendiri'), findsOneWidget);
    });

    testWidgets('Jangan tampilkan avatar untuk obrolan 1-on-1 (showSenderAvatar: false)', (tester) async {
      final msg = Message(
        id: 'msg_direct_1',
        roomId: 'room_direct',
        senderId: 'other_user',
        content: 'Pesan obrolan pribadi',
        type: MessageType.text,
        createdAt: DateTime.utc(2026, 11, 13, 10, 2),
        updatedAt: DateTime.utc(2026, 11, 13, 10, 2),
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: msg,
                isMe: false,
                senderName: null,
                showSenderAvatar: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(Avatar), findsNothing);
      expect(find.text('Pesan obrolan pribadi'), findsOneWidget);
    });

    testWidgets('ReactionsStrip terindentasi sejajar dengan bubble saat avatar aktif', (tester) async {
      final msg = Message(
        id: 'msg_reacted_1',
        roomId: 'room_group',
        senderId: 'member_bob',
        content: 'Pesan dengan reaksi',
        type: MessageType.text,
        createdAt: DateTime.utc(2026, 11, 13, 10, 3),
        updatedAt: DateTime.utc(2026, 11, 13, 10, 3),
        reactions: {
          '👍': ['user_1'],
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: msg,
                isMe: false,
                senderName: 'Bob',
                showSenderAvatar: true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final reactionsStripFinder = find.byType(ReactionsStrip);
      expect(reactionsStripFinder, findsOneWidget);

      final reactionsStrip = tester.widget<ReactionsStrip>(reactionsStripFinder);
      expect(reactionsStrip.leftIndent, 50.0);
    });

    testWidgets('Mengetuk avatar atau nama pengirim memicu onSenderTap', (tester) async {
      int tapCount = 0;
      final msg = Message(
        id: 'msg_tap_test_1',
        roomId: 'room_group',
        senderId: 'member_charlie',
        content: 'Ketuk foto profil saya!',
        type: MessageType.text,
        createdAt: DateTime.utc(2026, 11, 13, 10, 4),
        updatedAt: DateTime.utc(2026, 11, 13, 10, 4),
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: msg,
                isMe: false,
                senderName: 'Charlie',
                showSenderAvatar: true,
                onSenderTap: () => tapCount++,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Ketuk Avatar
      await tester.tap(find.byType(Avatar));
      await tester.pumpAndSettle();
      expect(tapCount, 1);

      // 2. Ketuk Nama Pengirim
      await tester.tap(find.text('Charlie'));
      await tester.pumpAndSettle();
      expect(tapCount, 2);
    });

    testWidgets('Bubble grup ringkas memiliki tinggi < 84 dp untuk pesan pendek', (tester) async {
      final msg = Message(
        id: 'msg_compact_1',
        roomId: 'room_group',
        senderId: 'member_alice',
        content: 'Rame',
        type: MessageType.text,
        createdAt: DateTime.utc(2026, 12, 24, 13, 21),
        updatedAt: DateTime.utc(2026, 12, 24, 13, 21),
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: ChatBubble(
                  key: const ValueKey('compact_bubble'),
                  message: msg,
                  isMe: false,
                  senderName: 'Alice',
                  showSenderAvatar: true,
                  showSenderName: true,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final size = tester.getSize(find.byType(ThemedBubbleContainer));
      expect(size.height, lessThan(84.0));
    });

    test('groupSenderColorFor bersifat deterministik untuk ID sama', () {
      final c1 = MekaarColors.groupSenderColorFor('alice_id', isDark: false);
      final c2 = MekaarColors.groupSenderColorFor('alice_id', isDark: false);
      final cDark = MekaarColors.groupSenderColorFor('alice_id', isDark: true);
      expect(c1, equals(c2));
      expect(MekaarColors.groupSenderPaletteLight, contains(c1));
      expect(MekaarColors.groupSenderPaletteDark, contains(cDark));
    });

    test('resolveMessageGroupPosition mengelompokkan pesan berurutan <= 5 menit', () {
      final t0 = DateTime.utc(2026, 12, 24, 13, 20);
      final mNewest = Message(
        id: 'm3',
        roomId: 'g1',
        senderId: 'alice',
        content: 'Ketiga',
        type: MessageType.text,
        createdAt: t0.add(const Duration(minutes: 2)),
        updatedAt: t0.add(const Duration(minutes: 2)),
      );
      final mMiddle = Message(
        id: 'm2',
        roomId: 'g1',
        senderId: 'alice',
        content: 'Kedua',
        type: MessageType.text,
        createdAt: t0.add(const Duration(minutes: 1)),
        updatedAt: t0.add(const Duration(minutes: 1)),
      );
      final mOldest = Message(
        id: 'm1',
        roomId: 'g1',
        senderId: 'alice',
        content: 'Pertama',
        type: MessageType.text,
        createdAt: t0,
        updatedAt: t0,
      );
      final mOther = Message(
        id: 'm0',
        roomId: 'g1',
        senderId: 'bob',
        content: 'Hai',
        type: MessageType.text,
        createdAt: t0.subtract(const Duration(minutes: 1)),
        updatedAt: t0.subtract(const Duration(minutes: 1)),
      );

      // Reverse order: index 0 = newest, index 3 = oldest
      final entries = [
        ChatItemEntry.message(mNewest),
        ChatItemEntry.message(mMiddle),
        ChatItemEntry.message(mOldest),
        ChatItemEntry.message(mOther),
      ];

      final posNewest = resolveMessageGroupPosition(entries, 0);
      expect(posNewest.showSenderName, isFalse);
      expect(posNewest.showAvatar, isTrue);

      final posMiddle = resolveMessageGroupPosition(entries, 1);
      expect(posMiddle.showSenderName, isFalse);
      expect(posMiddle.showAvatar, isFalse);

      final posOldest = resolveMessageGroupPosition(entries, 2);
      expect(posOldest.showSenderName, isTrue);
      expect(posOldest.showAvatar, isFalse);

      final posOther = resolveMessageGroupPosition(entries, 3);
      expect(posOther.showSenderName, isTrue);
      expect(posOther.showAvatar, isTrue);
    });

    testWidgets('ChatAppBar grup menampilkan ikon pencarian langsung', (tester) async {
      String? triggeredAction;
      final lastSeen = ValueNotifier<DateTime?>(null);
      final searchCtrl = TextEditingController();
      final focusNode = FocusNode();
      addTearDown(() {
        lastSeen.dispose();
        searchCtrl.dispose();
        focusNode.dispose();
      });

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ChatAppBar(
                chatId: 'room_group_1',
                chatName: 'mekaar team',
                avatarInitial: 'M',
                isGuardian: false,
                isGroup: true,
                participantCount: 3,
                otherLastSeenNotifier: lastSeen,
                isMuted: false,
                isSelectionMode: false,
                totalSelectedCount: 0,
                selectedMessageIds: const {},
                selectedCallIds: const {},
                rawMessages: const [],
                onClearSelection: () {},
                onReplySelectedMessage: () {},
                onEditSelectedMessage: (_) {},
                onCopySelectedMessages: () {},
                onForwardSelectedMessages: () {},
                onDownloadSelectedFiles: (_) {},
                onSaveSelectedToVault: (_) {},
                onDeleteSelectedMessages: (_) {},
                isSearching: false,
                searchQuery: '',
                searchController: searchCtrl,
                inChatSearchFocusNode: focusNode,
                onCloseSearch: () {},
                onSearchChanged: (_) {},
                onClearSearchQuery: () {},
                onAvatarTap: () {},
                onInitiateCall: (_) {},
                onMenuActionSelected: (action) => triggeredAction = action,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final searchBtn = find.byKey(const ValueKey('group_header_search_button'));
      expect(searchBtn, findsOneWidget);
      await tester.tap(searchBtn);
      await tester.pumpAndSettle();
      expect(triggeredAction, 'search');
    });
  });
}
