import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mekaar_chat/core/constants/dimensions.dart';
import 'package:mekaar_chat/core/providers/time_tick_provider.dart';
import 'package:mekaar_chat/core/utils/chat_text_formatter.dart';
import 'package:mekaar_chat/core/widgets/scroll_to_bottom_button.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/forwarding_protection_repository.dart';
import 'package:mekaar_chat/data/repositories/screen_protection_repository.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/providers/forwarding_protection_provider.dart';
import 'package:mekaar_chat/features/chat/providers/screen_protection_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_bottom_area.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_composer.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_message_list_view.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';

class _FakeChatThemeNotifier extends ChatThemeNotifier {
  _FakeChatThemeNotifier() {
    state = const AsyncValue.data(ChatThemePreference());
  }
}

class _FakeE2eeRoomStatusNotifier extends E2eeRoomStatusNotifier {
  _FakeE2eeRoomStatusNotifier(super.roomId) {
    state = E2eeRoomStatus.ready;
  }

  @override
  Future<void> initializeRoomSecurity({
    bool isGroup = false,
    int encryptionVersion = 0,
    String? peerUserId,
  }) async {
    state = E2eeRoomStatus.ready;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    GoogleFonts.config.allowRuntimeFetching = false;
    await initializeDateFormatting('id_ID', null);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Batch 4 — B5 Pengukuran Tinggi Composer Aktual & Hilangkan Angka Ajaib', () {
    test(
      'B5 helper: computeChatListBottomPadding dan computeChatFabBottomOffset menghitung offset dari tinggi terukur',
      () {
        expect(
          computeChatListBottomPadding(
            systemBottomInset: 24,
            measuredBottomAreaHeight: 96,
          ),
          equals(24 + 96 + MekaarSpacing.md),
        );
        expect(
          computeChatFabBottomOffset(
            systemBottomInset: 24,
            measuredBottomAreaHeight: 96,
          ),
          equals(24 + 96 + MekaarSpacing.sm),
        );
      },
    );

    testWidgets(
      'B5: ChatMessageListView memperbarui padding ListView & offset FAB seketika mengikuti perubahan tinggi bottomAreaHeightListenable',
      (tester) async {
        const roomId = 'room_b5_list';
        final ts = DateTime.parse('2026-12-06T10:00:00Z');
        final messages = [
          Message(
            id: 'msg_last_1',
            roomId: roomId,
            senderId: 'user_other',
            content: 'Bubble paling bawah wajib selalu terlihat penuh',
            type: MessageType.text,
            createdAt: ts,
            updatedAt: ts,
          ),
        ];

        final scrollController = ScrollController();
        final showScrollButton = ValueNotifier<bool>(true);
        final newMessageCount = ValueNotifier<int>(2);
        final bottomHeight = ValueNotifier<double>(88.0);
        addTearDown(() {
          scrollController.dispose();
          showScrollButton.dispose();
          newMessageCount.dispose();
          bottomHeight.dispose();
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              chatMessagesProvider(roomId).overrideWith(
                (ref) => Stream.value(messages),
              ),
              chatCallsProvider(roomId).overrideWith(
                (ref) => Stream.value(const []),
              ),
              roomScreenProtectionProvider(roomId).overrideWith(
                (ref) => Stream.value(const RoomScreenProtection.failClosed()),
              ),
              roomForwardingProtectionProvider(roomId).overrideWith(
                (ref) =>
                    Stream.value(const RoomForwardingProtection.failClosed()),
              ),
              chatThemeProvider.overrideWith((ref) => _FakeChatThemeNotifier()),
              timeTickProvider.overrideWith(
                (ref) => Stream.value(DateTime.parse('2026-12-06T10:01:00Z')),
              ),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: ChatMessageListView(
                  chatId: roomId,
                  isGroup: false,
                  isGuardian: false,
                  topAreaHeight: 56,
                  searchQuery: '',
                  scrollController: scrollController,
                  bottomAreaHeightListenable: bottomHeight,
                  hiddenCallIds: const {},
                  otherLastRead: null,
                  selectedMessageIds: const {},
                  selectedCallIds: const {},
                  reactionAnchorMessageId: null,
                  participantNames: const {},
                  showScrollButton: showScrollButton,
                  newMessageCount: newMessageCount,
                  onScrollToBottom: () {},
                  onToggleMessageSelection: (_) {},
                  onMessageLongPress: (_) {},
                  onToggleCallSelection: (_) {},
                  onCallLongPress: (_) {},
                  onInitiateCall: (_) {},
                  onDeleteSingleCall: (_) {},
                  onDeleteMessage: (_) {},
                  onUnsendMessage: (_) {},
                  onReplyMessage: (_) {},
                  onForwardMessage: (_) {},
                  onReactToMessage: (msg, emoji) {},
                  onSaveToVault: (_) {},
                  getSenderDisplayName: (_) => 'Lawan',
                ),
              ),
            ),
          ),
        );

        await tester.pump();
        await tester.pump();

        ListView findListView() => tester.widget<ListView>(find.byType(ListView));
        EdgeInsets findFabPadding() {
          final paddingFinder = find.ancestor(
            of: find.byType(ScrollToBottomButton),
            matching: find.byType(Padding),
          );
          final wrapper = tester.widgetList<Padding>(paddingFinder).firstWhere(
                (p) => p.padding is EdgeInsets && (p.padding as EdgeInsets).bottom > 0,
              );
          return wrapper.padding as EdgeInsets;
        }

        expect(
          (findListView().padding! as EdgeInsets).bottom,
          equals(88.0 + MekaarSpacing.md),
        );
        expect(findFabPadding().bottom, equals(88.0 + MekaarSpacing.sm));

        // Simulasikan composer membesar (multiline + preview reply + panel mention/emoji)
        bottomHeight.value = 342.0;
        await tester.pump();

        expect(
          (findListView().padding! as EdgeInsets).bottom,
          equals(342.0 + MekaarSpacing.md),
        );
        expect(findFabPadding().bottom, equals(342.0 + MekaarSpacing.sm));
      },
    );

    testWidgets(
      'B5: ChatBottomArea.onHeightChanged melaporkan tinggi awal dan perubahan tinggi saat multiline + preview reply + panel mention terbuka',
      (tester) async {
        final textController = TextEditingController();
        final focusNode = FocusNode();
        final composerKey = GlobalKey<ChatComposerState>();
        final reportedHeights = <double>[];
        final ts = DateTime.parse('2026-12-06T10:05:00Z');
        final replyTarget = Message(
          id: 'msg_reply_b5',
          roomId: 'room_b5_composer',
          senderId: 'user_other',
          content: 'Pesan yang dibalas untuk uji tinggi preview',
          type: MessageType.text,
          createdAt: ts,
          updatedAt: ts,
        );

        addTearDown(() {
          textController.dispose();
          focusNode.dispose();
        });

        Widget buildBottomArea({Message? reply}) {
          return ProviderScope(
            overrides: [
              chatThemeProvider.overrideWith((ref) => _FakeChatThemeNotifier()),
              e2eeRoomStatusProvider(
                'room_b5_composer',
              ).overrideWith(
                (ref) => _FakeE2eeRoomStatusNotifier('room_b5_composer'),
              ),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: ChatBottomArea(
                    chatId: 'room_b5_composer',
                    isGroup: true,
                    mentionCandidates: const [
                      GroupMentionCandidate(
                        id: 'u1',
                        username: 'salma',
                        displayName: 'Salma',
                      ),
                    ],
                    composerKey: composerKey,
                    textController: textController,
                    composerFocusNode: focusNode,
                    replyMessage: reply,
                    replySenderName: reply != null ? 'Salma' : null,
                    onSend: () {},
                    onCancelReply: () {},
                    onCancelEdit: () {},
                    onSendMedia: (
                      file,
                      type, {
                      caption,
                      isViewOnce,
                      albumId,
                    }) async {},
                    onRestoreE2ee: () {},
                    onHeightChanged: reportedHeights.add,
                  ),
                ),
              ),
            ),
          );
        }

        // 1. Kondisi awal ringkas
        await tester.pumpWidget(buildBottomArea());
        await tester.pump();
        await tester.pump();

        expect(reportedHeights, isNotEmpty);
        final initialHeight = reportedHeights.last;
        expect(initialHeight, greaterThan(40.0));

        // 2. Tambahkan reply preview + teks multiline penuh + trigger @mention
        textController.text = 'Baris 1\nBaris 2\nBaris 3\nBaris 4\n@sa';
        textController.selection = TextSelection.collapsed(
          offset: textController.text.length,
        );
        await tester.pumpWidget(buildBottomArea(reply: replyTarget));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        final expandedHeight = reportedHeights.last;
        expect(
          expandedHeight,
          greaterThan(initialHeight + 40.0),
          reason:
              'Tinggi terukur ChatBottomArea harus naik signifikan saat multiline + preview reply + panel mention muncul.',
        );
      },
    );

    test(
      'B5 source invariant: chat_message_list_view.dart bebas literal angka ajaib 130 / 270 / 120',
      () {
        final source = File(
          'lib/features/chat/widgets/chat_message_list_view.dart',
        ).readAsStringSync();

        expect(source.contains('270.0'), isFalse);
        expect(source.contains('130 +'), isFalse);
        expect(source.contains('+ 120 +'), isFalse);
      },
    );
  });
}
