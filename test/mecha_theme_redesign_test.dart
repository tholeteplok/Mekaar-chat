import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/mecha_theme_tokens.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/bubbles/themed_bubble_container.dart';
import 'package:mekaar_chat/core/widgets/bubbles/themed_bubble_painter.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';

void main() {
  group('Mecha Theme Redesign — Tugas 1 (Token, Resolver, Path, Clip)', () {
    testWidgets(
      'Path keluar 120x60 runcing kanan bawah & masuk runcing kiri atas, 1 kontur tertutup',
      (tester) async {
        const size = Size(120, 60);
        late ChatBubbleSpec outSpec;
        late ChatBubbleSpec inSpec;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(),
            home: Builder(
              builder: (context) {
                outSpec = ChatPresetResolver.getBubbleSpec(
                  ChatThemePreference.mecha,
                  context,
                  isMe: true,
                );
                inSpec = ChatPresetResolver.getBubbleSpec(
                  ChatThemePreference.mecha,
                  context,
                  isMe: false,
                );
                return const SizedBox();
              },
            ),
          ),
        );

        final outPath = ThemedBubblePainter(
          spec: outSpec,
          isMe: true,
        ).buildUnifiedPath(size);
        expect(outPath.contains(const Offset(119, 59)), isTrue);
        expect(outPath.contains(const Offset(1, 1)), isFalse);
        expect(outPath.contains(const Offset(119, 1)), isFalse);
        expect(outPath.contains(const Offset(1, 59)), isFalse);
        final outMetrics = outPath.computeMetrics().toList();
        expect(outMetrics.length, 1);
        expect(outMetrics.single.isClosed, isTrue);

        final inPath = ThemedBubblePainter(
          spec: inSpec,
          isMe: false,
        ).buildUnifiedPath(size);
        expect(inPath.contains(const Offset(1, 1)), isTrue);
        expect(inPath.contains(const Offset(119, 1)), isFalse);
        expect(inPath.contains(const Offset(119, 59)), isFalse);
        expect(inPath.contains(const Offset(1, 59)), isFalse);
        final inMetrics = inPath.computeMetrics().toList();
        expect(inMetrics.length, 1);
        expect(inMetrics.single.isClosed, isTrue);
      },
    );

    testWidgets(
      'Spec keluar & masuk terang/gelap sesuai token dan kontras >= 4.5',
      (tester) async {
        for (final brightness in const [Brightness.dark, Brightness.light]) {
          late ChatBubbleSpec outSpec;
          late ChatBubbleSpec inSpec;
          await tester.pumpWidget(
            MaterialApp(
              key: ValueKey(brightness),
              theme: ThemeData(brightness: brightness),
              home: Builder(
                builder: (context) {
                  outSpec = ChatPresetResolver.getBubbleSpec(
                    ChatThemePreference.mecha,
                    context,
                    isMe: true,
                  );
                  inSpec = ChatPresetResolver.getBubbleSpec(
                    ChatThemePreference.mecha,
                    context,
                    isMe: false,
                  );
                  return const SizedBox();
                },
              ),
            ),
          );

          expect(outSpec.backgroundColor, const Color(0xFFC24E00));
          expect(outSpec.textColor, Colors.white);
          expect(
            MekaarColors.contrastRatio(
              outSpec.textColor,
              outSpec.backgroundColor,
            ),
            greaterThanOrEqualTo(4.5),
          );
          expect(outSpec.shapeType, BubbleShapeType.mechaChamfered);
          expect(outSpec.tailType, BubbleTailType.mechaChamfer);

          if (brightness == Brightness.dark) {
            expect(inSpec.backgroundColor, MechaThemeTokens.incomingDarkBg);
            expect(inSpec.textColor, MechaThemeTokens.incomingDarkText);
            expect(inSpec.border?.top.color, MechaThemeTokens.incomingDarkBorder);
          } else {
            expect(inSpec.backgroundColor, MechaThemeTokens.incomingLightBg);
            expect(inSpec.textColor, MechaThemeTokens.incomingLightText);
            expect(inSpec.border?.top.color, MechaThemeTokens.incomingLightBorder);
          }
          expect(
            MekaarColors.contrastRatio(inSpec.textColor, inSpec.backgroundColor),
            greaterThanOrEqualTo(4.5),
          );
        }
      },
    );

    testWidgets(
      'isMechaPreference & override warna kustom tetap mempertahankan bentuk Mecha',
      (tester) async {
        expect(
          ChatPresetResolver.isMechaPreference(
            const ChatThemePreference(preset: ChatThemePreset.mecha),
          ),
          isTrue,
        );
        expect(
          ChatPresetResolver.isMechaPreference(
            const ChatThemePreference(preset: ChatThemePreset.glass),
          ),
          isTrue,
        );
        expect(
          ChatPresetResolver.isMechaPreference(
            const ChatThemePreference(preset: ChatThemePreset.glassmorphism),
          ),
          isTrue,
        );
        expect(
          ChatPresetResolver.isMechaPreference(
            const ChatThemePreference(preset: ChatThemePreset.fireflyNight),
          ),
          isTrue,
        );
        expect(
          ChatPresetResolver.isMechaPreference(
            const ChatThemePreference(
              preset: ChatThemePreset.mekaar,
              bubbleStyle: ChatBubbleStyle.mechaChamfer,
            ),
          ),
          isTrue,
        );
        expect(
          ChatPresetResolver.isMechaPreference(
            const ChatThemePreference(preset: ChatThemePreset.comic),
          ),
          isFalse,
        );
        expect(
          ChatPresetResolver.isMechaPreference(
            const ChatThemePreference(preset: ChatThemePreset.mekaar),
          ),
          isFalse,
        );

        const customPref = ChatThemePreference(
          preset: ChatThemePreset.mecha,
          bubbleStyle: ChatBubbleStyle.mechaChamfer,
          useCustomBubbleColors: true,
          outgoingColor1: '#1D4ED8',
        );
        late ChatBubbleSpec customSpec;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(),
            home: Builder(
              builder: (context) {
                customSpec = ChatPresetResolver.getBubbleSpec(
                  customPref,
                  context,
                  isMe: true,
                );
                return const SizedBox();
              },
            ),
          ),
        );
        expect(customSpec.shapeType, BubbleShapeType.mechaChamfered);
        expect(customSpec.backgroundColor, const Color(0xFF1D4ED8));
      },
    );

    testWidgets('ThemedBubbleContainer membungkus Mecha dengan ClipPath', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: Builder(
              builder: (context) {
                final spec = ChatPresetResolver.getBubbleSpec(
                  ChatThemePreference.mecha,
                  context,
                  isMe: true,
                );
                return ThemedBubbleContainer(
                  spec: spec,
                  isMe: true,
                  child: const Text('Mecha'),
                );
              },
            ),
          ),
        ),
      );
      expect(find.byType(ClipPath), findsOneWidget);
    });
  });
}
