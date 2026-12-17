import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/mecha_theme_tokens.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/avatar.dart';
import 'package:mekaar_chat/core/widgets/bubbles/reactions_strip.dart';
import 'package:mekaar_chat/core/widgets/bubbles/themed_bubble_container.dart';
import 'package:mekaar_chat/core/widgets/bubbles/themed_bubble_painter.dart';
import 'package:mekaar_chat/core/widgets/chat_date_separator.dart';
import 'package:mekaar_chat/core/widgets/custom_app_bar.dart';
import 'package:mekaar_chat/data/models/call_model.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/features/chat/widgets/call_history_bubble.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_composer.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_floating_reaction_pill.dart';
import 'package:mekaar_chat/features/chat/widgets/typing_indicator.dart';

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

  group('Mecha Theme Redesign — Tugas 2 (Chip tanggal + kartu panggilan)', () {
    testWidgets('ChatDateSeparator Mecha memakai ClipPath tanpa BorderRadius pil; non-Mecha tetap pil', (
      tester,
    ) async {
      final sampleDate = DateTime.utc(2026, 12, 15, 12, 0);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: Column(
              children: [
                ChatDateSeparator(date: sampleDate, isMecha: true),
                ChatDateSeparator(date: sampleDate, isMecha: false),
              ],
            ),
          ),
        ),
      );

      final mechaFinder = find.byWidgetPredicate(
        (w) => w is ChatDateSeparator && w.isMecha,
      );
      final nonMechaFinder = find.byWidgetPredicate(
        (w) => w is ChatDateSeparator && !w.isMecha,
      );

      expect(
        find.descendant(of: mechaFinder, matching: find.byType(ClipPath)),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: mechaFinder,
          matching: find.byWidgetPredicate(
            (w) =>
                w is Container &&
                w.decoration is BoxDecoration &&
                (w.decoration! as BoxDecoration).borderRadius != null,
          ),
        ),
        findsNothing,
      );

      expect(
        find.descendant(of: nonMechaFinder, matching: find.byType(ClipPath)),
        findsNothing,
      );
      expect(
        find.descendant(
          of: nonMechaFinder,
          matching: find.byWidgetPredicate(
            (w) =>
                w is Container &&
                w.decoration is BoxDecoration &&
                (w.decoration! as BoxDecoration).borderRadius != null,
          ),
        ),
        findsOneWidget,
      );
    });

    testWidgets('CallHistoryBubble Mecha tailless simetris & kartu dalam ber-ClipPath chamfer 8 dp', (
      tester,
    ) async {
      final call = CallModel(
        id: 'c1',
        roomId: 'r1',
        callerId: 'u2',
        receiverId: 'u1',
        callType: 'video',
        status: 'missed',
        createdAt: DateTime.utc(2026, 12, 15, 12, 53),
        updatedAt: DateTime.utc(2026, 12, 15, 12, 53),
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: ThemeData.dark(),
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  final mechaSpec = ChatPresetResolver.getBubbleSpec(
                    ChatThemePreference.mecha,
                    context,
                    isMe: false,
                  );
                  final mekaarSpec = ChatPresetResolver.getBubbleSpec(
                    ChatThemePreference.mekaar,
                    context,
                    isMe: false,
                  );
                  return Column(
                    children: [
                      CallHistoryBubble(
                        key: const Key('mecha_call'),
                        call: call,
                        isMe: false,
                        bubbleSpec: mechaSpec,
                      ),
                      CallHistoryBubble(
                        key: const Key('mekaar_call'),
                        call: call,
                        isMe: false,
                        bubbleSpec: mekaarSpec,
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      );

      final mechaBubbleContainer = tester.widget<ThemedBubbleContainer>(
        find.descendant(
          of: find.byKey(const Key('mecha_call')),
          matching: find.byType(ThemedBubbleContainer),
        ),
      );
      expect(mechaBubbleContainer.spec.tailType, BubbleTailType.none);
      final symPath = ThemedBubblePainter(
        spec: mechaBubbleContainer.spec,
        isMe: false,
      ).buildUnifiedPath(const Size(120, 60));
      expect(symPath.contains(const Offset(1, 1)), isFalse);
      expect(symPath.contains(const Offset(119, 1)), isFalse);
      expect(symPath.contains(const Offset(119, 59)), isFalse);
      expect(symPath.contains(const Offset(1, 59)), isFalse);

      final mechaInnerCard = tester.widget<Container>(
        find.descendant(
          of: find.byKey(const Key('mecha_call')),
          matching: find.byKey(const Key('call_history_inner_card')),
        ),
      );
      expect(mechaInnerCard.decoration, isNull);

      final nonMechaInnerCard = tester.widget<Container>(
        find.descendant(
          of: find.byKey(const Key('mekaar_call')),
          matching: find.byKey(const Key('call_history_inner_card')),
        ),
      );
      expect(
        (nonMechaInnerCard.decoration! as BoxDecoration).borderRadius,
        isNotNull,
      );
    });
  });

  group('Mecha Theme Redesign — Tugas 3 (Reaksi: lencana + pemilih melayang)', () {
    testWidgets('ReactionsStrip & ChatFloatingReactionPill Mecha ber-ClipPath dan callback tap aktif', (
      tester,
    ) async {
      String? stripEmoji;
      String? pillEmoji;

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: Column(
              children: [
                ReactionsStrip(
                  reactions: const {'👍': ['u1', 'u2']},
                  isMe: true,
                  isMecha: true,
                  onReact: (e) => stripEmoji = e,
                ),
                ChatFloatingReactionPill(
                  isMe: false,
                  isMecha: true,
                  onReact: (e) => pillEmoji = e,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byType(ReactionsStrip),
          matching: find.byType(ClipPath),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(ChatFloatingReactionPill),
          matching: find.byType(ClipPath),
        ),
        findsOneWidget,
      );

      await tester.tap(find.text('👍 2'));
      await tester.pump();
      expect(stripEmoji, '👍');

      await tester.tap(find.text('❤️'));
      await tester.pump();
      expect(pillEmoji, '❤️');
    });
  });

  group('Mecha Theme Redesign — Tugas 4 (Avatar reticle + header)', () {
    testWidgets('Header Mecha memuat avatar reticle & garis bawah cyan 1,5 dp; non-Mecha & Avatar bawaan tanpa reticle', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: Column(
              children: [
                const CustomAppBar(
                  key: Key('mecha_header'),
                  isMaterialHeader: true,
                  isMecha: true,
                  title: 'Salma',
                  subtitle: 'sedang mengetik...',
                  avatarInitial: 'S',
                ),
                const CustomAppBar(
                  key: Key('default_header'),
                  isMaterialHeader: true,
                  isMecha: false,
                  title: 'Salma',
                  avatarInitial: 'S',
                ),
                const Avatar(
                  key: Key('plain_avatar'),
                  initial: 'A',
                  size: 40,
                ),
              ],
            ),
          ),
        ),
      );

      final mechaAvatar = tester.widget<Avatar>(
        find.descendant(
          of: find.byKey(const Key('mecha_header')),
          matching: find.byType(Avatar),
        ),
      );
      expect(mechaAvatar.showReticle, isTrue);
      expect(
        find.descendant(
          of: find.byKey(const Key('mecha_header')),
          matching: find.byWidgetPredicate(
            (w) => w is SizedBox && w.width == 44 && w.height == 44,
          ),
        ),
        findsOneWidget,
      );

      final mechaHeaderContainer = tester.widget<Container>(
        find.descendant(
          of: find.byKey(const Key('mecha_header')),
          matching: find.byWidgetPredicate(
            (w) =>
                w is Container &&
                w.decoration is BoxDecoration &&
                (w.decoration! as BoxDecoration).border is Border,
          ),
        ).first,
      );
      final bottomBorder =
          ((mechaHeaderContainer.decoration! as BoxDecoration).border! as Border)
              .bottom;
      expect(bottomBorder.color, MechaThemeTokens.cyanHud);
      expect(bottomBorder.width, 1.5);

      final defaultAvatar = tester.widget<Avatar>(
        find.descendant(
          of: find.byKey(const Key('default_header')),
          matching: find.byType(Avatar),
        ),
      );
      expect(defaultAvatar.showReticle, isFalse);

      final plainAvatar = tester.widget<Avatar>(
        find.byKey(const Key('plain_avatar')),
      );
      expect(plainAvatar.showReticle, isFalse);
      expect(
        find.descendant(
          of: find.byKey(const Key('mecha_header')),
          matching: find.byKey(const Key('mecha_avatar_reticle')),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('default_header')),
          matching: find.byKey(const Key('mecha_avatar_reticle')),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('plain_avatar')),
          matching: find.byKey(const Key('mecha_avatar_reticle')),
        ),
        findsNothing,
      );
    });
  });

  group('Mecha Theme Redesign — Tugas 5 (Komposer + tombol aksi)', () {
    testWidgets('Komposer Mecha memuat ClipPath chamfer, inset 2,5 dp, tombol kirim oranye & panggil onSend; non-Mecha tetap kapsul', (
      tester,
    ) async {
      final controller = TextEditingController(text: 'Halo Mecha');
      addTearDown(controller.dispose);
      var sentCount = 0;

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: ThemeData.dark(),
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  final mechaRoom = ChatPresetResolver.getRoomThemeSpec(
                    ChatThemePreference.mecha,
                    context,
                  );
                  return ChatComposer(
                    key: const Key('mecha_composer'),
                    controller: controller,
                    replyMessage: null,
                    roomThemeSpec: mechaRoom,
                    onSend: () => sentCount++,
                    onCancelReply: () {},
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final frameFinder = find.byKey(const Key('mecha_composer_frame'));
      final glassFinder = find.byKey(const Key('mecha_composer_glass'));
      expect(frameFinder, findsOneWidget);
      expect(glassFinder, findsOneWidget);
      expect(
        find.descendant(of: frameFinder, matching: find.byType(ClipPath)),
        findsWidgets,
      );

      final frameRect = tester.getRect(frameFinder);
      final glassRect = tester.getRect(glassFinder);
      expect(glassRect.left - frameRect.left, closeTo(2.5, 0.01));
      expect(frameRect.right - glassRect.right, closeTo(2.5, 0.01));
      expect(glassRect.top - frameRect.top, closeTo(2.5, 0.01));
      expect(frameRect.bottom - glassRect.bottom, closeTo(2.5, 0.01));

      final actionBtnFinder = find.byKey(const Key('mecha_composer_action_btn'));
      expect(actionBtnFinder, findsOneWidget);
      await tester.tap(actionBtnFinder);
      await tester.pump();
      expect(sentCount, 1);

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: ThemeData.dark(),
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  final mekaarRoom = ChatPresetResolver.getRoomThemeSpec(
                    ChatThemePreference.mekaar,
                    context,
                  );
                  return ChatComposer(
                    key: const Key('mekaar_composer'),
                    controller: controller,
                    replyMessage: null,
                    roomThemeSpec: mekaarRoom,
                    onSend: () => sentCount++,
                    onCancelReply: () {},
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const Key('mecha_composer_frame')), findsNothing);
    });
  });

  group('Mecha Theme Redesign — Tugas 6 (Robot mengetik)', () {
    testWidgets('TypingIndicator Mecha memuat mecha_typing_robot tanpa tiga titik, aman saat disableAnimations=true, dan non-Mecha tetap tiga titik', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: const Scaffold(
              body: Column(
                children: [
                  TypingIndicator(
                    key: Key('mecha_typing'),
                    isMecha: true,
                  ),
                  TypingIndicator(
                    key: Key('default_typing'),
                    isMecha: false,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const Key('mecha_typing')),
          matching: find.byKey(const ValueKey('mecha_typing_robot')),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('mecha_typing')),
          matching: find.byType(AnimatedBuilder),
        ),
        findsWidgets,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('default_typing')),
          matching: find.byKey(const ValueKey('mecha_typing_robot')),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('default_typing')),
          matching: find.byType(Container),
        ),
        findsNWidgets(4), // 1 outer bubble + 3 dots
      );
    });
  });

  group('Mecha Theme Redesign — Panel Dalam Bubble Keluar', () {
    testWidgets('mecha_bubble_keluar_panel_dalam_terlihat', (tester) async {
      expect(MechaThemeTokens.bubbleInnerPanelInset, 2.5);
      expect(
        MekaarColors.contrastRatio(
          Colors.white,
          MechaThemeTokens.outgoingInnerFill,
        ),
        greaterThanOrEqualTo(4.5),
      );

      for (final brightness in const [Brightness.dark, Brightness.light]) {
        late ChatBubbleSpec outSpec;
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('inner_panel_$brightness'),
            theme: ThemeData(brightness: brightness),
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  outSpec = ChatPresetResolver.getBubbleSpec(
                    ChatThemePreference.mecha,
                    context,
                    isMe: true,
                  );
                  return ThemedBubbleContainer(
                    spec: outSpec,
                    isMe: true,
                    isSelected: true,
                    child: const Text('Pesan keluar'),
                  );
                },
              ),
            ),
          ),
        );

        final path = ThemedBubblePainter(
          spec: outSpec,
          isMe: true,
          isDark: brightness == Brightness.dark,
        ).buildUnifiedPath(const Size(120, 60));
        expect(path.contains(const Offset(119, 59)), isTrue);
        expect(path.contains(const Offset(1, 1)), isFalse);
        expect(find.byType(ClipPath), findsOneWidget);
      }
    });
  });
}
