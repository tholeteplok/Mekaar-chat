import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/candy_theme_tokens.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/eco_theme_tokens.dart';
import 'package:mekaar_chat/core/constants/neuro_theme_tokens.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/bubbles/themed_bubble_container.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/features/chat/widgets/typing_indicator.dart';

void main() {
  group('Contrast ratios for Neuro / Candy Pop / Solar Punk tokens', () {
    test('Neuro light/dark text, subtitles, sender, timestamps, send icon >= 4.5', () {
      expect(
        MekaarColors.contrastRatio(
          NeuroThemeTokens.outLightText,
          NeuroThemeTokens.outLightStart,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          NeuroThemeTokens.textLight,
          NeuroThemeTokens.clayLightEnd,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          NeuroThemeTokens.outDarkText,
          NeuroThemeTokens.outDark,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          NeuroThemeTokens.textDark,
          NeuroThemeTokens.clayDarkEnd,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          NeuroThemeTokens.coralOnDarkIcon,
          NeuroThemeTokens.coral,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          NeuroThemeTokens.timestampLight,
          NeuroThemeTokens.clayLightEnd,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          NeuroThemeTokens.timestampInDark,
          NeuroThemeTokens.clayDarkEnd,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          NeuroThemeTokens.timestampOutDark,
          NeuroThemeTokens.outDark,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          NeuroThemeTokens.senderNameLight,
          NeuroThemeTokens.clayLightEnd,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          NeuroThemeTokens.senderNameDark,
          NeuroThemeTokens.clayDarkEnd,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(NeuroThemeTokens.timestampLight.a, 1.0);
      expect(NeuroThemeTokens.timestampInDark.a, 1.0);
      expect(NeuroThemeTokens.timestampOutDark.a, 1.0);
    });

    test('Candy Pop light/dark text, accent text, timestamps, send icon >= 4.5', () {
      expect(
        MekaarColors.contrastRatio(
          CandyThemeTokens.outText,
          CandyThemeTokens.outStart,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          CandyThemeTokens.outText,
          CandyThemeTokens.outEnd,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          CandyThemeTokens.textLight,
          CandyThemeTokens.incomingBgLight,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          CandyThemeTokens.textDark,
          CandyThemeTokens.incomingBgDark,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          CandyThemeTokens.sendIconColor,
          CandyThemeTokens.skyBlue,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          CandyThemeTokens.accentTextLight,
          CandyThemeTokens.incomingBgLight,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          CandyThemeTokens.accentTextDark,
          CandyThemeTokens.incomingBgDark,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          CandyThemeTokens.timestampOutLight,
          CandyThemeTokens.outEnd,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          CandyThemeTokens.timestampInLight,
          CandyThemeTokens.incomingBgLight,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          CandyThemeTokens.timestampInDark,
          CandyThemeTokens.incomingBgDark,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(CandyThemeTokens.timestampOutLight.a, 1.0);
      expect(CandyThemeTokens.timestampInLight.a, 1.0);
      expect(CandyThemeTokens.timestampInDark.a, 1.0);
    });

    test('Solar Punk (eco) light/dark text, chips, timestamps, send icon >= 4.5', () {
      expect(
        MekaarColors.contrastRatio(
          EcoThemeTokens.incomingTextLight,
          EcoThemeTokens.incomingBgLight,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          EcoThemeTokens.outgoingTextLight,
          EcoThemeTokens.outgoingBgLight,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          EcoThemeTokens.incomingTextDark,
          EcoThemeTokens.incomingBgDark,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          EcoThemeTokens.outgoingTextDark,
          EcoThemeTokens.outgoingBgDark,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          EcoThemeTokens.sunIconColor,
          EcoThemeTokens.sunAccent,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          EcoThemeTokens.sunBorderLight,
          EcoThemeTokens.roomBgLight,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          EcoThemeTokens.timestampInLight,
          EcoThemeTokens.incomingBgLight,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          EcoThemeTokens.timestampOutLight,
          EcoThemeTokens.outgoingBgLight,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          EcoThemeTokens.timestampInDark,
          EcoThemeTokens.incomingBgDark,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          EcoThemeTokens.timestampOutDark,
          EcoThemeTokens.outgoingBgDark,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(EcoThemeTokens.timestampInLight.a, 1.0);
      expect(EcoThemeTokens.timestampOutLight.a, 1.0);
      expect(EcoThemeTokens.timestampInDark.a, 1.0);
      expect(EcoThemeTokens.timestampOutDark.a, 1.0);
    });
  });

  group('Geometry, tail inset, local overrides, and custom colors', () {
    test('Solar Punk leaf has diagonal 4/20 radii and zero tail inset', () {
      final incoming = EcoThemeTokens.leafBorderRadius(isMe: false);
      expect(incoming.topLeft, const Radius.circular(4));
      expect(incoming.topRight, const Radius.circular(20));
      expect(incoming.bottomLeft, const Radius.circular(20));
      expect(incoming.bottomRight, const Radius.circular(4));

      final outgoing = EcoThemeTokens.leafBorderRadius(isMe: true);
      expect(outgoing.topLeft, const Radius.circular(20));
      expect(outgoing.topRight, const Radius.circular(4));
      expect(outgoing.bottomLeft, const Radius.circular(4));
      expect(outgoing.bottomRight, const Radius.circular(20));

      expect(
        ThemedBubbleContainer.tailInsetFor(BubbleTailType.none),
        equals(0.0),
      );
      expect(
        ThemedBubbleContainer.tailInsetFor(BubbleTailType.neuroNotchBottom),
        equals(0.0),
      );
    });

    test('Local bubble styles do not activate room theme flags', () {
      const neuroBubbleOnly = ChatThemePreference(
        preset: ChatThemePreset.mekaar,
        bubbleStyle: ChatBubbleStyle.neumorphicSoft,
      );
      const candyBubbleOnly = ChatThemePreference(
        preset: ChatThemePreset.mekaar,
        bubbleStyle: ChatBubbleStyle.classicRounded,
      );
      const ecoBubbleOnly = ChatThemePreference(
        preset: ChatThemePreset.mekaar,
        bubbleStyle: ChatBubbleStyle.solarpunkLeaf,
      );

      expect(ChatPresetResolver.isNeuroPreference(neuroBubbleOnly), isFalse);
      expect(ChatPresetResolver.isNeuroBubbleStyle(neuroBubbleOnly), isTrue);

      expect(ChatPresetResolver.isCandyPreference(candyBubbleOnly), isFalse);
      expect(ChatPresetResolver.isCandyBubbleStyle(candyBubbleOnly), isTrue);

      expect(ChatPresetResolver.isEcoPreference(ecoBubbleOnly), isFalse);
      expect(ChatPresetResolver.isEcoBubbleStyle(ecoBubbleOnly), isTrue);
    });

    testWidgets('Custom single-color bubble clears preset gradient on Candy and Neuro', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(),
          home: Builder(
            builder: (context) {
              final neuroCustom = ChatThemePreference.neuro.copyWith(
                useCustomBubbleColors: true,
                outgoingColor1: '#1E3A8A',
                outgoingColor2: null,
              );
              final candyCustom = ChatThemePreference.candy.copyWith(
                useCustomBubbleColors: true,
                outgoingColor1: '#701A75',
                outgoingColor2: null,
              );

              final neuroSpec = ChatPresetResolver.getBubbleSpec(
                neuroCustom,
                context,
                isMe: true,
              );
              final candySpec = ChatPresetResolver.getBubbleSpec(
                candyCustom,
                context,
                isMe: true,
              );

              expect(neuroSpec.gradient, isNull);
              expect(neuroSpec.shapeType, BubbleShapeType.neuroClay);
              expect(candySpec.gradient, isNull);
              expect(candySpec.shapeType, BubbleShapeType.candyRounded);
              return const SizedBox();
            },
          ),
        ),
      );
    });

    testWidgets('Room header ink matches specification without fallback', (tester) async {
      for (final isDark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('header_ink_$isDark'),
            theme: isDark ? ThemeData.dark() : ThemeData.light(),
            home: Builder(
              builder: (context) {
                final neuro = ChatPresetResolver.getRoomThemeSpec(
                  ChatThemePreference.neuro,
                  context,
                );
                expect(neuro.textColor, NeuroThemeTokens.textPrimary(isDark: isDark));

                final candy = ChatPresetResolver.getRoomThemeSpec(
                  ChatThemePreference.candy,
                  context,
                );
                expect(candy.textColor, CandyThemeTokens.textPrimary(isDark: isDark));

                final eco = ChatPresetResolver.getRoomThemeSpec(
                  ChatThemePreference.eco,
                  context,
                );
                expect(eco.textColor, EcoThemeTokens.textPrimary(isDark: isDark));
                return const SizedBox();
              },
            ),
          ),
        );
      }
    });
  });

  group('Typing indicators for Neuro, Candy Pop, and Solar Punk (Reduce Motion)', () {
    testWidgets('All three themed indicators render statically when animations disabled', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: true),
            child: Scaffold(
              body: Column(
                children: [
                  TypingIndicator(isNeuro: true),
                  TypingIndicator(isCandy: true),
                  TypingIndicator(isEco: true),
                ],
              ),
            ),
          ),
        ),
      );

      expect(find.byKey(const ValueKey('neuro_typing_pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('candy_typing_pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('eco_typing_leaf_bubble')), findsOneWidget);
      expect(find.byKey(const ValueKey('eco_typing_leaves')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
