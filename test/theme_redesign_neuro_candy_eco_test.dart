import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/candy_theme_tokens.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/eco_theme_tokens.dart';
import 'package:mekaar_chat/core/constants/neuro_theme_tokens.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/core/widgets/chat_date_separator.dart';
import 'package:mekaar_chat/data/models/call_model.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/features/chat/widgets/call_history_bubble.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_composer.dart';
import 'package:mekaar_chat/features/chat/widgets/typing_indicator.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';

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

  group('Audit 339fa63 regression matrix', () {
    test('Legacy aliases resolve to canonical Neuro, Candy, and Eco room specs', () {
      expect(ChatPresetResolver.isNeuroPreset(ChatThemePreset.neumorphism), isTrue);
      expect(ChatPresetResolver.isCandyPreset(ChatThemePreset.candyPop), isTrue);
      expect(ChatPresetResolver.isCandyPreset(ChatThemePreset.isometric3d), isTrue);
      expect(ChatPresetResolver.isEcoPreset(ChatThemePreset.solarpunk), isTrue);
    });

    testWidgets('Default wallpapers match spec room background colors', (tester) async {
      for (final isDark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('wp_$isDark'),
            theme: isDark ? ThemeData.dark() : ThemeData.light(),
            home: Builder(
              builder: (context) {
                final neuroWp = ChatPresetResolver.buildWallpaper(
                  ChatThemePreference.neuro,
                  context,
                ) as Positioned;
                expect(
                  (neuroWp.child as ColoredBox).color,
                  NeuroThemeTokens.roomBg(isDark: isDark),
                );

                final candyWp = ChatPresetResolver.buildWallpaper(
                  ChatThemePreference.candy,
                  context,
                ) as Positioned;
                expect(
                  (candyWp.child as ColoredBox).color,
                  CandyThemeTokens.roomBg(isDark: isDark),
                );

                final ecoWp = ChatPresetResolver.buildWallpaper(
                  ChatThemePreference.eco,
                  context,
                ) as Positioned;
                expect(
                  (ecoWp.child as ColoredBox).color,
                  EcoThemeTokens.roomBg(isDark: isDark),
                );
                return const SizedBox();
              },
            ),
          ),
        );
      }
    });

    testWidgets('Neuro date separator uses sunken roomBg surface', (tester) async {
      for (final isDark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('date_neuro_$isDark'),
            theme: isDark ? ThemeData.dark() : ThemeData.light(),
            home: Scaffold(
              body: ChatDateSeparator(
                date: DateTime.utc(2026, 12, 19, 10, 0),
                isNeuro: true,
              ),
            ),
          ),
        );
        final chip = tester.widget<Container>(find.byKey(const Key('neuro_date_chip')));
        final dec = chip.decoration! as BoxDecoration;
        expect(dec.color, NeuroThemeTokens.roomBg(isDark: isDark));
        expect(dec.gradient, isNull);
      }
    });

    testWidgets('Deleted messages stay neutral gray with theme shape on Neuro, Candy, Eco', (tester) async {
      final now = DateTime.utc(2026, 12, 19, 10, 0);
      final cases = <(ChatThemePreference, BubbleShapeType)>[
        (ChatThemePreference.neuro, BubbleShapeType.neuroClay),
        (ChatThemePreference.candy, BubbleShapeType.candyRounded),
        (ChatThemePreference.eco, BubbleShapeType.solarLeafBox),
      ];
      for (final (pref, expectedShape) in cases) {
        for (final isDark in [false, true]) {
          final msg = Message(
            id: 'del-${pref.preset.name}-$isDark',
            roomId: 'r1',
            senderId: 'u1',
            content: '',
            type: MessageType.text,
            isDeleted: true,
            createdAt: now,
            updatedAt: now,
          );
          await tester.pumpWidget(
            ProviderScope(
              key: ValueKey('scope_del_${pref.preset.name}_$isDark'),
              overrides: [
                chatThemeProvider.overrideWith(
                  (_) => _FixedChatThemeNotifier(pref),
                ),
              ],
              child: MaterialApp(
                theme: isDark ? ThemeData.dark() : ThemeData.light(),
                home: Scaffold(body: ChatBubble(message: msg, isMe: true)),
              ),
            ),
          );
          final container = tester.widget<ThemedBubbleContainer>(
            find.byType(ThemedBubbleContainer),
          );
          expect(container.spec.isDeleted, isTrue);
          expect(container.spec.gradient, isNull);
          expect(container.spec.shapeType, expectedShape);
          expect(container.spec.boxShadow, isNull);
        }
      }
    });

    testWidgets('CallHistoryBubble follows active preset shape/tail on Neuro/Candy/Eco and uses outgoing side on Eco', (tester) async {
      final now = DateTime.utc(2026, 12, 19, 10, 0);
      final call = CallModel(
        id: 'call-1',
        roomId: 'r1',
        callerId: 'me',
        receiverId: 'other',
        callType: 'video',
        status: 'ended',
        durationSeconds: 27,
        createdAt: now,
        updatedAt: now,
      );
      final cases = <(ChatThemePreference, BubbleShapeType, BubbleTailType)>[
        (ChatThemePreference.neuro, BubbleShapeType.neuroClay, BubbleTailType.neuroNotchBottom),
        (ChatThemePreference.candy, BubbleShapeType.candyRounded, BubbleTailType.candyTeardropTop),
        (ChatThemePreference.eco, BubbleShapeType.solarLeafBox, BubbleTailType.none),
      ];
      for (final (pref, expectedShape, expectedTail) in cases) {
        await tester.pumpWidget(
          ProviderScope(
            key: ValueKey('scope_call_${pref.preset.name}'),
            overrides: [
              chatThemeProvider.overrideWith(
                (_) => _FixedChatThemeNotifier(pref),
              ),
            ],
            child: MaterialApp(
              theme: ThemeData.light(),
              home: Scaffold(
                body: CallHistoryBubble(call: call, isMe: true),
              ),
            ),
          ),
        );
        final container = tester.widget<ThemedBubbleContainer>(
          find.byType(ThemedBubbleContainer),
        );
        expect(container.spec.shapeType, expectedShape);
        expect(container.spec.tailType, expectedTail);
        expect(container.isMe, isTrue);
        expect(find.text('27 dtk'), findsOneWidget);
        expect(find.textContaining('Keluar •'), findsNothing);
      }
    });

    testWidgets('ChatComposer inline reply preview stays within composer width and left of main action button', (tester) async {
      final controller = TextEditingController();
      final focusNode = FocusNode();
      addTearDown(controller.dispose);
      addTearDown(focusNode.dispose);

      final reply = Message(
        id: 'm-reply',
        roomId: 'r1',
        senderId: 'other',
        content: 'Lagi wae main iki',
        type: MessageType.text,
        createdAt: DateTime.utc(2026, 12, 19, 10, 0),
        updatedAt: DateTime.utc(2026, 12, 19, 10, 0),
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: ThemeData.light(),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: ChatComposer(
                  controller: controller,
                  focusNode: focusNode,
                  replyMessage: reply,
                  replySenderName: 'Kakak M3',
                  onCancelReply: () {},
                  enabled: true,
                  canSend: true,
                  onSend: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final replyFinder = find.byKey(const ValueKey('composer_reply_preview'));
      final actionFinder = find.bySemanticsLabel('Rekam suara');
      expect(replyFinder, findsOneWidget);
      expect(actionFinder, findsOneWidget);

      final replyRect = tester.getRect(replyFinder);
      final actionRect = tester.getRect(actionFinder);
      expect(replyRect.right, lessThan(actionRect.left));
    });

    testWidgets('Neuro Tafsir A: dark-colored bubbles are sunken and light-colored bubbles are raised', (tester) async {
      for (final isDark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('neuro_tafsir_a_$isDark'),
            theme: isDark ? ThemeData.dark() : ThemeData.light(),
            home: Builder(
              builder: (context) {
                final outgoing = ChatPresetResolver.getBubbleSpec(
                  ChatThemePreference.neuro,
                  context,
                  isMe: true,
                );
                final incoming = ChatPresetResolver.getBubbleSpec(
                  ChatThemePreference.neuro,
                  context,
                  isMe: false,
                );
                if (isDark) {
                  // Dark mode: outgoing (#83CAE2) raised, incoming (navy) sunken
                  expect(outgoing.hasInsetDeboss, isFalse);
                  expect(outgoing.boxShadow, isNotNull);
                  expect(incoming.hasInsetDeboss, isTrue);
                  expect(incoming.boxShadow, isNull);
                } else {
                  // Light mode: outgoing (dark blue) sunken, incoming (clay light) raised
                  expect(outgoing.hasInsetDeboss, isTrue);
                  expect(outgoing.boxShadow, isNull);
                  expect(incoming.hasInsetDeboss, isFalse);
                  expect(incoming.boxShadow, isNotNull);
                }
                return const SizedBox();
              },
            ),
          ),
        );
      }
    });
  });
}

class _FixedChatThemeNotifier extends ChatThemeNotifier {
  _FixedChatThemeNotifier(ChatThemePreference pref) {
    state = AsyncValue.data(pref);
  }
}
