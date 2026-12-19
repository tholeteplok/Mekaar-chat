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

          if (brightness == Brightness.dark) {
            expect(outSpec.backgroundColor, MechaThemeTokens.armorWhite);
            expect(outSpec.textColor, MechaThemeTokens.navyText);
            expect(outSpec.border?.top.color, MechaThemeTokens.armorWhite);
          } else {
            expect(outSpec.backgroundColor, MechaThemeTokens.navy);
            expect(outSpec.textColor, Colors.white);
            expect(outSpec.border?.top.color, MechaThemeTokens.navy);
          }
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
            expect(inSpec.border?.top.color, MechaThemeTokens.slateFrame);
          } else {
            expect(inSpec.backgroundColor, MechaThemeTokens.armorWhite);
            expect(inSpec.textColor, MechaThemeTokens.navyText);
            expect(inSpec.border?.top.color, MechaThemeTokens.navy);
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
          isFalse,
        );
        expect(
          ChatPresetResolver.isMechaBubbleStyle(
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

    testWidgets('CallHistoryBubble Mecha mengikuti ekor chamfer & satu lapis ringkas', (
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
      expect(mechaBubbleContainer.spec.tailType, BubbleTailType.mechaChamfer);
      final symPath = ThemedBubblePainter(
        spec: mechaBubbleContainer.spec,
        isMe: false,
      ).buildUnifiedPath(const Size(120, 60));
      expect(symPath.contains(const Offset(1, 1)), isTrue);
      expect(symPath.contains(const Offset(119, 1)), isFalse);
      expect(symPath.contains(const Offset(119, 59)), isFalse);
      expect(symPath.contains(const Offset(1, 59)), isFalse);

      // Satu lapis tanpa kartu kotak bersarang di dalam bubble Mecha & default.
      final mechaInnerCard = tester.widget<ConstrainedBox>(
        find.descendant(
          of: find.byKey(const Key('mecha_call')),
          matching: find.byKey(const Key('call_history_inner_card')),
        ),
      );
      expect(mechaInnerCard.constraints.minWidth, 184);

      final nonMechaInnerCard = tester.widget<ConstrainedBox>(
        find.descendant(
          of: find.byKey(const Key('mekaar_call')),
          matching: find.byKey(const Key('call_history_inner_card')),
        ),
      );
      expect(nonMechaInnerCard.constraints.minWidth, 184);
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

      expect(
        find.descendant(
          of: find.byKey(const Key('mecha_header')),
          matching: find.byKey(const Key('mecha_header_polyline')),
        ),
        findsOneWidget,
      );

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
          MechaThemeTokens.navyInner,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        MekaarColors.contrastRatio(
          MechaThemeTokens.navyText,
          MechaThemeTokens.armorWhiteInner,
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

  group('Mecha Theme Redesign — Palet Putih Armor, Navy, Merah Aksen', () {
    testWidgets('mecha_palet_putih_navy_merah_terang_gelap', (tester) async {
      // 1. Verifikasi seluruh token warna persis dari acuan
      expect(MechaThemeTokens.armorWhite, const Color(0xFFF4F7FA));
      expect(MechaThemeTokens.armorWhiteInner, const Color(0xFFE2EAF1));
      expect(MechaThemeTokens.headerLightBg, const Color(0xFFEBF0F5));
      expect(MechaThemeTokens.navy, const Color(0xFF1D4E6B));
      expect(MechaThemeTokens.navyInner, const Color(0xFF173F5C));
      expect(MechaThemeTokens.navyText, const Color(0xFF102A43));
      expect(MechaThemeTokens.slateFrame, const Color(0xFF334E68));
      expect(MechaThemeTokens.slateSoft, const Color(0xFF9FB3C8));
      expect(MechaThemeTokens.slateMuted, const Color(0xFF486581));
      expect(MechaThemeTokens.incomingDarkBg, const Color(0xFF16283C));
      expect(MechaThemeTokens.incomingDarkInner, const Color(0xFF122132));
      expect(MechaThemeTokens.incomingDarkText, const Color(0xFFE6F2FA));
      expect(MechaThemeTokens.headerDarkBg, const Color(0xFF122030));
      expect(MechaThemeTokens.darkCanvas, const Color(0xFF0D1622));
      expect(MechaThemeTokens.redAccent, const Color(0xFFE63A2E));
      expect(MechaThemeTokens.orangeMicro, const Color(0xFFFF7A1A));
      expect(MechaThemeTokens.cyanHud, const Color(0xFF00E5FF));
      expect(MechaThemeTokens.cyanLight, const Color(0xFF0891B2));

      // 2. Kontras wajib >= 4.5 untuk seluruh pasangan teks/latar utama & subteks
      expect(MekaarColors.contrastRatio(Colors.white, MechaThemeTokens.navy), greaterThanOrEqualTo(4.5));
      expect(MekaarColors.contrastRatio(Colors.white, MechaThemeTokens.navyInner), greaterThanOrEqualTo(4.5));
      expect(MekaarColors.contrastRatio(MechaThemeTokens.navyText, MechaThemeTokens.armorWhite), greaterThanOrEqualTo(4.5));
      expect(MekaarColors.contrastRatio(MechaThemeTokens.navyText, MechaThemeTokens.armorWhiteInner), greaterThanOrEqualTo(4.5));
      expect(MekaarColors.contrastRatio(MechaThemeTokens.navyText, MechaThemeTokens.headerLightBg), greaterThanOrEqualTo(4.5));
      expect(MekaarColors.contrastRatio(MechaThemeTokens.slateMuted, MechaThemeTokens.headerLightBg), greaterThanOrEqualTo(4.5));
      expect(MekaarColors.contrastRatio(MechaThemeTokens.slateSoft, MechaThemeTokens.headerDarkBg), greaterThanOrEqualTo(4.5));
      expect(MekaarColors.contrastRatio(MechaThemeTokens.incomingDarkText, MechaThemeTokens.incomingDarkBg), greaterThanOrEqualTo(4.5));

      // 3. Pemetaan bubble keluar-masuk & header terang/gelap + polyline turun 5 dp
      for (final brightness in const [Brightness.light, Brightness.dark]) {
        final isDark = brightness == Brightness.dark;
        late ChatBubbleSpec outSpec;
        late ChatBubbleSpec inSpec;
        late ChatRoomThemeSpec roomSpec;
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('palet_$brightness'),
            theme: ThemeData(brightness: brightness),
            home: Scaffold(
              body: Builder(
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
                  roomSpec = ChatPresetResolver.getRoomThemeSpec(
                    ChatThemePreference.mecha,
                    context,
                  );
                  return const CustomAppBar(
                    isMaterialHeader: true,
                    isMecha: true,
                    title: 'Salma',
                    avatarInitial: 'S',
                  );
                },
              ),
            ),
          ),
        );

        expect(outSpec.backgroundColor, isDark ? MechaThemeTokens.armorWhite : MechaThemeTokens.navy);
        expect(outSpec.textColor, isDark ? MechaThemeTokens.navyText : Colors.white);
        expect(inSpec.backgroundColor, isDark ? MechaThemeTokens.incomingDarkBg : MechaThemeTokens.armorWhite);
        expect(inSpec.border?.top.color, isDark ? MechaThemeTokens.slateFrame : MechaThemeTokens.navy);
        expect(roomSpec.glassBackgroundColor, isDark ? MechaThemeTokens.headerDarkBg : MechaThemeTokens.headerLightBg);
        expect(find.byKey(const Key('mecha_header_polyline')), findsOneWidget);
      }

      // 4. Polyline header acuan 360: dari y=1 turun 5 dp ke y=6
      final dividerPath = MechaThemeTokens.buildHeaderDividerPath(360);
      final bounds = dividerPath.getBounds();
      expect(bounds.top, closeTo(1.0, 0.01));
      expect(bounds.bottom, closeTo(6.0, 0.01));
      expect(bounds.height, closeTo(5.0, 0.01));
    });
  });

  group('Mecha Theme Redesign — Latar Panel Armor Garis Tipis', () {
    testWidgets('mecha_latar_panel_armor_garis_tipis', (tester) async {
      expect(MechaArmorPanelPainter.lineStrokeWidth, 1.0);
      expect(MechaArmorPanelPainter.maxPatternOpacity, lessThanOrEqualTo(0.10));

      for (final brightness in const [Brightness.light, Brightness.dark]) {
        final isDark = brightness == Brightness.dark;
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('wallpaper_$brightness'),
            theme: ThemeData(brightness: brightness),
            home: Scaffold(
              body: Stack(
                children: [
                  Builder(
                    builder: (context) => ChatPresetResolver.buildWallpaper(
                      ChatThemePreference.mecha,
                      context,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

        final customPaint = tester.widget<CustomPaint>(
          find.byKey(const Key('mecha_armor_panel_wallpaper')),
        );
        expect(customPaint.painter, isA<MechaArmorPanelPainter>());

        final bgContainer = tester.widget<Container>(
          find.ancestor(
            of: find.byKey(const Key('mecha_armor_panel_wallpaper')),
            matching: find.byType(Container),
          ).first,
        );
        expect(
          bgContainer.color,
          isDark ? MechaThemeTokens.darkCanvas : MechaThemeTokens.armorWhite,
        );
      }
    });
  });
}
