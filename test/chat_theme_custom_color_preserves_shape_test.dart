import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/comic_theme_tokens.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';

void main() {
  group('Custom Color Preserves Bubble Shapes & Tails Test', () {
    testWidgets('Custom outgoing color preserves Mecha Chamfer shape & tail',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Builder(
            builder: (context) {
              const pref = ChatThemePreference(
                preset: ChatThemePreset.custom,
                bubbleStyle: ChatBubbleStyle.mechaChamfer,
                useCustomBubbleColors: true,
                outgoingColor1: '#FF0055', // Custom Crimson Pink
                outgoingColor2: '#AA0033',
              );

              final spec = ChatPresetResolver.getBubbleSpec(
                pref,
                context,
                isMe: true,
              );

              // Verification: Shape and Tail must remain Mecha Chamfer!
              expect(spec.shapeType, equals(BubbleShapeType.mechaChamfered));
              expect(spec.tailType, equals(BubbleTailType.mechaChamfer));
              // Color must be the custom color!
              expect(spec.backgroundColor, equals(const Color(0xFFFF0055)));
              expect(spec.gradient, isNotNull);

              return const SizedBox();
            },
          ),
        ),
      );
    });

    testWidgets('Custom incoming color preserves Comic Box shape, beak & 2.5px border',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Builder(
            builder: (context) {
              const pref = ChatThemePreference(
                preset: ChatThemePreset.custom,
                bubbleStyle: ChatBubbleStyle.playfulOutlined,
                useCustomBubbleColors: true,
                incomingColor1: '#00AAFF', // Custom Ocean Blue
              );

              final spec = ChatPresetResolver.getBubbleSpec(
                pref,
                context,
                isMe: false,
              );

              // Verification: Comic box shape, beak tail and border remain!
              expect(spec.shapeType, equals(BubbleShapeType.comicBox));
              expect(spec.tailType, equals(BubbleTailType.comicBeakBottom));
              expect(spec.border, isNotNull);
              expect(spec.border!.top.width, equals(MekaarComicMetrics.borderWidth));
              expect(spec.backgroundColor, equals(const Color(0xFF00AAFF)));

              return const SizedBox();
            },
          ),
        ),
      );
    });

    testWidgets(
        'Custom outgoing color in Dark Mode Comic preset preserves yellow border and hard offset shadow',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Builder(
            builder: (context) {
              const pref = ChatThemePreference(
                preset: ChatThemePreset.comic,
                bubbleStyle: ChatBubbleStyle.playfulOutlined,
                useCustomBubbleColors: true,
                outgoingColor1: '#1E293B',
              );

              final spec = ChatPresetResolver.getBubbleSpec(
                pref,
                context,
                isMe: true,
              );

              expect(spec.shapeType, equals(BubbleShapeType.comicBox));
              expect(spec.backgroundColor, equals(const Color(0xFF1E293B)));
              expect(spec.border, isNotNull);
              expect(
                spec.border!.top.color,
                equals(MekaarComicPalette.dark.outgoingBorder),
              );
              expect(spec.boxShadow, isNotNull);
              expect(
                spec.boxShadow!.first.offset,
                equals(MekaarComicMetrics.shadowOffset),
              );
              expect(spec.boxShadow!.first.blurRadius, equals(0));

              return const SizedBox();
            },
          ),
        ),
      );
    });

    testWidgets('Custom color preserves Pixel Craft 3D bevel and stepped voxel shape',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(),
          home: Builder(
            builder: (context) {
              const pref = ChatThemePreference(
                preset: ChatThemePreset.custom,
                bubbleStyle: ChatBubbleStyle.pixelGardenStyle,
                useCustomBubbleColors: true,
                outgoingColor1: '#228833',
              );

              final spec = ChatPresetResolver.getBubbleSpec(
                pref,
                context,
                isMe: true,
              );

              expect(spec.shapeType, equals(BubbleShapeType.pixelSteppedVoxel));
              expect(spec.voxelBevel, isNotNull);
              expect(spec.backgroundColor, equals(const Color(0xFF228833)));

              return const SizedBox();
            },
          ),
        ),
      );
    });

    testWidgets('Custom color preserves Neuro UI 24/6 Tafsir A raised/sunken shape and 4dp rim',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Builder(
            builder: (context) {
              const pref = ChatThemePreference(
                preset: ChatThemePreset.custom,
                bubbleStyle: ChatBubbleStyle.neumorphicSoft,
                useCustomBubbleColors: true,
                outgoingColor1: '#334455',
                incomingColor1: '#223344',
              );

              final outgoing = ChatPresetResolver.getBubbleSpec(
                pref,
                context,
                isMe: true,
              );
              // Dark mode outgoing is raised
              expect(outgoing.shapeType, equals(BubbleShapeType.neuroClay));
              expect(outgoing.tailType, equals(BubbleTailType.neuroNotchBottom));
              expect(outgoing.borderRadius.topLeft, const Radius.circular(24));
              expect(outgoing.borderRadius.bottomRight, const Radius.circular(6));
              expect(outgoing.border?.top.width, 4.0);
              expect(outgoing.hasInsetDeboss, isFalse);
              expect(outgoing.boxShadow, isNotNull);
              expect(outgoing.boxShadow!.length, greaterThanOrEqualTo(2));
              expect(outgoing.backgroundColor, equals(const Color(0xFF334455)));

              final incoming = ChatPresetResolver.getBubbleSpec(
                pref,
                context,
                isMe: false,
              );
              // Dark mode incoming preserves sunken deboss
              expect(incoming.shapeType, equals(BubbleShapeType.neuroClay));
              expect(incoming.hasInsetDeboss, isTrue);
              expect(incoming.boxShadow, isNull);
              expect(incoming.backgroundColor, equals(const Color(0xFF223344)));

              return const SizedBox();
            },
          ),
        ),
      );
    });
  });
}
