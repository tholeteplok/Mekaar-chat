import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/data/models/call_model.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/features/chat/widgets/call_history_bubble.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_composer.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';

class _TestChatThemeNotifier extends ChatThemeNotifier {
  _TestChatThemeNotifier(ChatThemePreference initial) {
    state = AsyncValue.data(initial);
  }
}

Widget _wrapWithTheme({
  required ChatThemePreference pref,
  required Brightness brightness,
  required Widget child,
}) {
  return ProviderScope(
    overrides: [
      chatThemeProvider.overrideWith((ref) => _TestChatThemeNotifier(pref)),
    ],
    child: MaterialApp(
      theme: ThemeData(
        brightness: brightness,
        colorScheme: brightness == Brightness.dark
            ? const ColorScheme.dark()
            : const ColorScheme.light(),
      ),
      home: Scaffold(body: Center(child: child)),
    ),
  );
}

void main() {
  group('kustomisasi_tema_tidak_bocor_ke_komponen_lain', () {
    testWidgets(
      'warna bubble kustom hanya mengubah bubble, tidak mengubah room spec atau call history card',
      (tester) async {
        const customOutgoingHex = '#FF5722';
        const customIncomingHex = '#2E7D32';
        const expectedOutgoing = Color(0xFFFF5722);
        const expectedIncoming = Color(0xFF2E7D32);

        final sampleCall = CallModel(
          id: 'call-1',
          roomId: 'room-1',
          callerId: 'user-me',
          receiverId: 'user-other',
          callType: 'voice',
          status: 'ended',
          durationSeconds: 42,
          createdAt: DateTime.utc(2026, 12, 17, 12, 0),
          updatedAt: DateTime.utc(2026, 12, 17, 12, 1),
        );

        for (final preset in [
          ChatThemePreset.mekaar,
          ChatThemePreset.mecha,
          ChatThemePreset.comic,
        ]) {
          for (final brightness in [Brightness.light, Brightness.dark]) {
            final basePref = ChatThemePreference(preset: preset);
            final customPref = basePref.copyWith(
              useCustomBubbleColors: true,
              outgoingColor1: customOutgoingHex,
              incomingColor1: customIncomingHex,
            );

            late ChatRoomThemeSpec baseRoom;
            late ChatRoomThemeSpec customRoom;
            late ChatBubbleSpec baseOutBubble;
            late ChatBubbleSpec customOutBubble;
            late ChatBubbleSpec baseInBubble;
            late ChatBubbleSpec customInBubble;

            await tester.pumpWidget(
              _wrapWithTheme(
                pref: basePref,
                brightness: brightness,
                child: Builder(
                  builder: (context) {
                    baseRoom = ChatPresetResolver.getRoomThemeSpec(
                      basePref,
                      context,
                    );
                    customRoom = ChatPresetResolver.getRoomThemeSpec(
                      customPref,
                      context,
                    );
                    baseOutBubble = ChatPresetResolver.getBubbleSpec(
                      basePref,
                      context,
                      isMe: true,
                    );
                    customOutBubble = ChatPresetResolver.getBubbleSpec(
                      customPref,
                      context,
                      isMe: true,
                    );
                    baseInBubble = ChatPresetResolver.getBubbleSpec(
                      basePref,
                      context,
                      isMe: false,
                    );
                    customInBubble = ChatPresetResolver.getBubbleSpec(
                      customPref,
                      context,
                      isMe: false,
                    );
                    return const SizedBox.shrink();
                  },
                ),
              ),
            );

            // Warna bubble berubah sesuai pilihan kustom
            expect(customOutBubble.backgroundColor, expectedOutgoing);
            expect(customInBubble.backgroundColor, expectedIncoming);
            expect(
              customOutBubble.backgroundColor,
              isNot(baseOutBubble.backgroundColor),
            );
            expect(
              customInBubble.backgroundColor,
              isNot(baseInBubble.backgroundColor),
            );

            // ChatRoomThemeSpec identik antara base dan custom color
            expect(customRoom.preset, baseRoom.preset);
            expect(
              customRoom.primaryAccentColor,
              baseRoom.primaryAccentColor,
            );
            expect(
              customRoom.secondaryAccentColor,
              baseRoom.secondaryAccentColor,
            );
            expect(customRoom.iconColor, baseRoom.iconColor);
            expect(customRoom.textColor, baseRoom.textColor);
            expect(customRoom.subtitleColor, baseRoom.subtitleColor);
            expect(customRoom.glassBorder, baseRoom.glassBorder);
            expect(
              customRoom.glassBackgroundColor,
              baseRoom.glassBackgroundColor,
            );

            // CallHistoryBubble tidak ikut berubah warna bubble kustom
            await tester.pumpWidget(
              _wrapWithTheme(
                pref: customPref,
                brightness: brightness,
                child: CallHistoryBubble(
                  call: sampleCall,
                  isMe: true,
                  currentUserId: 'user-me',
                ),
              ),
            );
            await tester.pumpAndSettle();

            final decoratedBoxes = tester.widgetList<DecoratedBox>(
              find.descendant(
                of: find.byType(CallHistoryBubble),
                matching: find.byType(DecoratedBox),
              ),
            );
            final hasCustomOutgoingBg = decoratedBoxes.any((box) {
              final dec = box.decoration;
              return dec is BoxDecoration && dec.color == expectedOutgoing;
            });
            expect(
              hasCustomOutgoingBg,
              isFalse,
              reason:
                  'CallHistoryBubble tidak boleh memakai warna bubble keluar kustom pada preset $preset ($brightness)',
            );
          }
        }
      },
    );

    testWidgets(
      'bentuk bubble kustom (Mecha/Comic/Neuro/Pixel/Eco) hanya mengubah bubble, tidak mengubah room spec atau preferensi ruang',
      (tester) async {
        const bubbleStyles = [
          ChatBubbleStyle.modernPill,
          ChatBubbleStyle.classicRounded,
          ChatBubbleStyle.mechaChamfer,
          ChatBubbleStyle.playfulOutlined,
          ChatBubbleStyle.neumorphicSoft,
          ChatBubbleStyle.pixelGardenStyle,
          ChatBubbleStyle.solarpunkLeaf,
          ChatBubbleStyle.glassmorphism,
        ];

        for (final brightness in [Brightness.light, Brightness.dark]) {
          const basePref = ChatThemePreference(preset: ChatThemePreset.mekaar);
          late ChatRoomThemeSpec baseRoom;

          await tester.pumpWidget(
            _wrapWithTheme(
              pref: basePref,
              brightness: brightness,
              child: Builder(
                builder: (context) {
                  baseRoom = ChatPresetResolver.getRoomThemeSpec(
                    basePref,
                    context,
                  );
                  for (final style in bubbleStyles) {
                    final styledPref = basePref.copyWith(bubbleStyle: style);
                    final styledRoom = ChatPresetResolver.getRoomThemeSpec(
                      styledPref,
                      context,
                    );
                    final outBubble = ChatPresetResolver.getBubbleSpec(
                      styledPref,
                      context,
                      isMe: true,
                    );

                    // Room spec & preferensi ruang tetap mengikuti preset mekaar
                    expect(styledRoom.preset, baseRoom.preset);
                    expect(
                      styledRoom.primaryAccentColor,
                      baseRoom.primaryAccentColor,
                    );
                    expect(
                      styledRoom.secondaryAccentColor,
                      baseRoom.secondaryAccentColor,
                    );
                    expect(styledRoom.iconColor, baseRoom.iconColor);
                    expect(styledRoom.textColor, baseRoom.textColor);
                    expect(styledRoom.subtitleColor, baseRoom.subtitleColor);
                    expect(styledRoom.glassBorder, baseRoom.glassBorder);
                    expect(
                      styledRoom.glassBackgroundColor,
                      baseRoom.glassBackgroundColor,
                    );
                    expect(
                      ChatPresetResolver.isMechaPreference(styledPref),
                      isFalse,
                    );
                    expect(
                      ChatPresetResolver.isComicPreference(styledPref),
                      isFalse,
                    );

                    // Bubble spec tetap mengikuti bentuk yang dipilih
                    if (style == ChatBubbleStyle.mechaChamfer) {
                      expect(
                        outBubble.shapeType,
                        BubbleShapeType.mechaChamfered,
                      );
                      expect(
                        ChatPresetResolver.isMechaBubbleStyle(styledPref),
                        isTrue,
                      );
                    } else if (style == ChatBubbleStyle.playfulOutlined) {
                      expect(outBubble.shapeType, BubbleShapeType.comicBox);
                      expect(
                        ChatPresetResolver.isComicBubbleStyle(styledPref),
                        isTrue,
                      );
                    }
                  }
                  return const SizedBox.shrink();
                },
              ),
            ),
          );
        }
      },
    );

    testWidgets(
      'font kustom dan textScale hanya memengaruhi teks pesan, bukan komposer atau pesan sistem',
      (tester) async {
        const customFontPref = ChatThemePreference(
          preset: ChatThemePreset.mekaar,
          customFontFamily: 'DotGothic16',
          textScale: 1.4,
        );

        final controller = TextEditingController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          _wrapWithTheme(
            pref: customFontPref,
            brightness: Brightness.light,
            child: ChatComposer(
              controller: controller,
              replyMessage: null,
              onSend: () {},
              onCancelReply: () {},
            ),
          ),
        );
        await tester.pump();

        final textField = tester.widget<TextField>(find.byType(TextField));
        expect(textField.style?.fontSize, 16.0);
        expect(
          textField.style?.fontFamily,
          isNot(contains('DotGothic16')),
        );
        expect(textField.decoration?.hintStyle?.fontSize, 16.0);

        final systemMessage = Message(
          id: 'sys-1',
          roomId: 'room-1',
          senderId: '',
          content: 'Enkripsi aktif',
          type: MessageType.system,
          createdAt: DateTime.utc(2026, 12, 17, 12, 0),
          updatedAt: DateTime.utc(2026, 12, 17, 12, 0),
        );

        await tester.pumpWidget(
          _wrapWithTheme(
            pref: customFontPref,
            brightness: Brightness.light,
            child: ChatBubble(
              message: systemMessage,
              isMe: false,
            ),
          ),
        );
        await tester.pump();

        final sysText = tester.widget<Text>(find.text('Enkripsi aktif'));
        expect(sysText.style?.fontSize, 11.0);
      },
    );
  });
}
