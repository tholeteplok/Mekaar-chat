import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/bubbles/image_bubble.dart';
import 'package:mekaar_chat/core/widgets/bubbles/media_album_bubble.dart';
import 'package:mekaar_chat/core/widgets/bubbles/themed_bubble_container.dart';
import 'package:mekaar_chat/core/widgets/bubbles/video_bubble.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';

class _TestChatThemeNotifier extends ChatThemeNotifier {
  _TestChatThemeNotifier(ChatThemePreference pref) {
    state = AsyncValue.data(pref);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final tailedPrefs = [
    ChatThemePreference.mekaar,
    ChatThemePreference.comic,
    ChatThemePreference.neuro,
    ChatThemePreference.eco,
    ChatThemePreference.candy,
    ChatThemePreference.pixel,
  ];

  group('P2 — Regresi Geometri Media Terpotong di Badan Bubble', () {
    for (final pref in tailedPrefs) {
      for (final isMe in const [true, false]) {
        testWidgets(
          '${pref.preset.name} (isMe=$isMe): lebar ImageBubble & VideoBubble == lebar badan bubble (tanpa zona paruh)',
          (tester) async {
            final now = DateTime.now().toUtc();
            final imgMsg = Message(
              id: 'img-${pref.preset.name}-$isMe',
              roomId: 'room-geo',
              senderId: isMe ? 'me' : 'peer',
              type: MessageType.image,
              content: '',
              mediaUrl: 'https://example.com/img.enc',
              createdAt: now,
              updatedAt: now,
            );
            final vidMsg = Message(
              id: 'vid-${pref.preset.name}-$isMe',
              roomId: 'room-geo',
              senderId: isMe ? 'me' : 'peer',
              type: MessageType.video,
              content: '',
              mediaUrl: 'https://example.com/vid.enc',
              createdAt: now,
              updatedAt: now,
            );

            const imgBubbleKey = ValueKey('img_bubble_outer');
            const vidBubbleKey = ValueKey('vid_bubble_outer');
            double expectedTail = 0;

            await tester.pumpWidget(
              ProviderScope(
                child: MaterialApp(
                  home: Scaffold(
                    body: SingleChildScrollView(
                      child: Builder(
                        builder: (context) {
                          final spec = ChatPresetResolver.getBubbleSpec(
                            pref,
                            context,
                            isMe: isMe,
                          );
                          expectedTail = ThemedBubbleContainer.tailInsetFor(
                            spec.tailType,
                          );
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                width: 240 + expectedTail,
                                child: ThemedBubbleContainer(
                                  key: imgBubbleKey,
                                  spec: spec,
                                  isMe: isMe,
                                  customPadding: EdgeInsets.zero,
                                  child: ImageBubble(
                                    message: imgMsg,
                                    textColor: spec.textColor,
                                    isMe: isMe,
                                    caption: 'Foto uji',
                                    onViewOnceOpened: () {},
                                  ),
                                ),
                              ),
                              const SizedBox(height: 12),
                              SizedBox(
                                width: 240 + expectedTail,
                                child: ThemedBubbleContainer(
                                  key: vidBubbleKey,
                                  spec: spec,
                                  isMe: isMe,
                                  customPadding: EdgeInsets.zero,
                                  child: VideoBubble(
                                    message: vidMsg,
                                    textColor: spec.textColor,
                                    isMe: isMe,
                                  ),
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();

            if (pref.preset == ChatThemePreset.neuro ||
                pref.preset == ChatThemePreset.eco) {
              expect(expectedTail, equals(0.0));
            } else {
              expect(expectedTail, greaterThan(0));
            }
            final imgOuterRect = tester.getRect(find.byKey(imgBubbleKey));
            final imgInnerRect = tester.getRect(find.byType(ImageBubble));
            expect(
              imgInnerRect.width,
              closeTo(imgOuterRect.width - expectedTail, 0.01),
            );

            final vidOuterRect = tester.getRect(find.byKey(vidBubbleKey));
            final vidInnerRect = tester.getRect(find.byType(VideoBubble));
            expect(
              vidInnerRect.width,
              closeTo(vidOuterRect.width - expectedTail, 0.01),
            );
            if (isMe) {
              expect(
                vidOuterRect.right - vidInnerRect.right,
                closeTo(expectedTail, 0.01),
              );
            } else {
              expect(
                vidInnerRect.left - vidOuterRect.left,
                closeTo(expectedTail, 0.01),
              );
            }
          },
        );
      }
    }

    testWidgets(
      'MediaAlbumBubble: grid kolase foto selalu berada di dalam badan bubble tanpa masuk zona paruh',
      (tester) async {
        final now = DateTime.now().toUtc();
        const pref = ChatThemePreference.mekaar;
        for (final isMe in const [true, false]) {
            final msgs = [
              Message(
                id: 'alb-1-${pref.preset.name}-$isMe',
                roomId: 'room-alb',
                senderId: isMe ? 'me' : 'peer',
                type: MessageType.image,
                content: '',
                mediaUrl: 'https://example.com/1.enc',
                createdAt: now,
                updatedAt: now,
              ),
              Message(
                id: 'alb-2-${pref.preset.name}-$isMe',
                roomId: 'room-alb',
                senderId: isMe ? 'me' : 'peer',
                type: MessageType.image,
                content: '',
                mediaUrl: 'https://example.com/2.enc',
                createdAt: now,
                updatedAt: now,
              ),
            ];

            double expectedTail = 0;
            await tester.pumpWidget(
              ProviderScope(
                overrides: [
                  chatThemeProvider.overrideWith(
                    (_) => _TestChatThemeNotifier(pref),
                  ),
                ],
                child: MaterialApp(
                  home: Scaffold(
                    body: Builder(
                      builder: (context) {
                        final spec = ChatPresetResolver.getBubbleSpec(
                          pref,
                          context,
                          isMe: isMe,
                        );
                        expectedTail = ThemedBubbleContainer.tailInsetFor(
                          spec.tailType,
                        );
                        return MediaAlbumBubble(
                          messages: msgs,
                          isMe: isMe,
                        );
                      },
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();

            final outerRect = tester.getRect(find.byType(ThemedBubbleContainer));
            final innerColRect = tester.getRect(
              find
                  .descendant(
                    of: find.byType(ThemedBubbleContainer),
                    matching: find.byType(Column),
                  )
                  .first,
            );
            expect(
              innerColRect.width,
              lessThanOrEqualTo(outerRect.width - expectedTail),
            );
            if (isMe) {
              expect(
                outerRect.right - innerColRect.right,
                greaterThanOrEqualTo(expectedTail + 6.0 - 0.01),
              );
            } else {
              expect(
                innerColRect.left - outerRect.left,
                greaterThanOrEqualTo(expectedTail + 6.0 - 0.01),
              );
            }
          }
      },
    );
  });
}
