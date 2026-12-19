import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/bubbles/themed_bubble_container.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Paket P8 — Gambar & Media Bubble Terpotong di Badan (Tanpa Zona Ekor)', () {
    for (final pref in [
      ChatThemePreference.mekaar,
      ChatThemePreference.comic,
      ChatThemePreference.neuro,
      ChatThemePreference.eco,
    ]) {
      for (final isMe in const [true, false]) {
        for (final brightness in const [Brightness.light, Brightness.dark]) {
          testWidgets(
            '${pref.preset.name} (${brightness.name}, isMe=$isMe): konten customPadding EdgeInsets.zero berlebar == badan bubble (lebar - tailW)',
            (tester) async {
              const bubbleKey = ValueKey('bubble_outer');
              const mediaKey = ValueKey('media_child');
              double expectedTail = 0;

              await tester.pumpWidget(
                MaterialApp(
                  theme: brightness == Brightness.dark
                      ? ThemeData.dark()
                      : ThemeData.light(),
                  home: Scaffold(
                    body: Center(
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
                          return SizedBox(
                            width: 260,
                            child: ThemedBubbleContainer(
                              key: bubbleKey,
                              spec: spec,
                              isMe: isMe,
                              customPadding: EdgeInsets.zero,
                              child: const SizedBox(
                                key: mediaKey,
                                width: double.infinity,
                                height: 140,
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              );

              if (pref.preset == ChatThemePreset.neuro ||
                  pref.preset == ChatThemePreset.eco) {
                expect(expectedTail, equals(0.0));
              } else {
                expect(expectedTail, greaterThan(0));
              }
              final bubbleRect = tester.getRect(find.byKey(bubbleKey));
              final mediaRect = tester.getRect(find.byKey(mediaKey));

              expect(
                mediaRect.width,
                closeTo(bubbleRect.width - expectedTail, 0.01),
              );
              if (isMe) {
                expect(mediaRect.left, closeTo(bubbleRect.left, 0.01));
                expect(
                  bubbleRect.right - mediaRect.right,
                  closeTo(expectedTail, 0.01),
                );
              } else {
                expect(
                  mediaRect.left - bubbleRect.left,
                  closeTo(expectedTail, 0.01),
                );
                expect(mediaRect.right, closeTo(bubbleRect.right, 0.01));
              }
            },
          );
        }
      }
    }

    testWidgets(
      'Media album (customPadding EdgeInsets.all(6)) tetap menjaga jarak 6 + tailW di sisi ekor',
      (tester) async {
        for (final isMe in const [true, false]) {
          const bubbleKey = ValueKey('album_outer');
          const albumKey = ValueKey('album_inner');

          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData.light(),
              home: Scaffold(
                body: Center(
                  child: Builder(
                    builder: (context) {
                      final spec = ChatPresetResolver.getBubbleSpec(
                        ChatThemePreference.comic,
                        context,
                        isMe: isMe,
                      );
                      return SizedBox(
                        width: 240,
                        child: ThemedBubbleContainer(
                          key: bubbleKey,
                          spec: spec,
                          isMe: isMe,
                          customPadding: const EdgeInsets.all(6),
                          child: const SizedBox(
                            key: albumKey,
                            width: double.infinity,
                            height: 120,
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          );

          final bubbleRect = tester.getRect(find.byKey(bubbleKey));
          final albumRect = tester.getRect(find.byKey(albumKey));

          // 6dp kiri + 6dp kanan + 10dp tailComic = 22dp
          expect(albumRect.width, closeTo(bubbleRect.width - 22.0, 0.01));
          if (isMe) {
            expect(bubbleRect.right - albumRect.right, closeTo(16.0, 0.01));
          } else {
            expect(albumRect.left - bubbleRect.left, closeTo(16.0, 0.01));
          }
        }
      },
    );
  });
}
