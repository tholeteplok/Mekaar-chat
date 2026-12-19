import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/mecha_theme_tokens.dart';
import 'package:mekaar_chat/core/constants/pixel_theme_tokens.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/emoji_pack_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/features/chat/providers/emoji_pack_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_composer.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:solar_icons/solar_icons.dart';

class _TestChatThemeNotifier
    extends StateNotifier<AsyncValue<ChatThemePreference>>
    implements ChatThemeNotifier {
  _TestChatThemeNotifier(ChatThemePreference initial)
    : super(AsyncValue.data(initial));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeEmojiCatalogController extends EmojiCatalogController {
  @override
  Future<List<EmojiPack>> build() async => [];
}

class _FakeInstalledPacksController extends InstalledPacksController {
  @override
  InstalledPacksState build() => const InstalledPacksState(slugs: {});
}

Widget _wrap({
  required ChatThemePreference pref,
  required Brightness brightness,
  required Widget child,
}) {
  return ProviderScope(
    key: ValueKey((pref, brightness)),
    overrides: [
      chatThemeProvider.overrideWith((_) => _TestChatThemeNotifier(pref)),
      emojiCatalogProvider.overrideWith(_FakeEmojiCatalogController.new),
      installedPacksProvider.overrideWith(_FakeInstalledPacksController.new),
    ],
    child: MaterialApp(
      theme: ThemeData(
        brightness: brightness,
        colorScheme: brightness == Brightness.dark
            ? const ColorScheme.dark()
            : const ColorScheme.light(),
      ),
      home: Scaffold(body: child),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('chip_pengalih_pixel_kecil_bukan_tombol_kamera_ganda', (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);

    for (final brightness in [Brightness.light, Brightness.dark]) {
      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(
        _wrap(
          pref: ChatThemePreference.pixel,
          brightness: brightness,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: ChatComposer(
              controller: controller,
              replyMessage: null,
              onSend: () {},
              onCancelReply: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      // Hanya tepat 1 tombol aksi utama terracotta
      expect(
        find.byKey(const ValueKey('pixel_composer_action_btn')),
        findsOneWidget,
      );
      final chipFinder = find.byKey(
        const ValueKey('pixel_composer_switcher_chip'),
      );
      expect(chipFinder, findsOneWidget);

      // Chip pengalih berukuran kecil (< 44x44)
      final chipSize = tester.getSize(chipFinder);
      expect(chipSize.width, lessThan(44));
      expect(chipSize.height, lessThan(36));

      // Mode awal = mic -> chip menampilkan ikon alternatif camera + altArrowUp
      expect(
        find.descendant(
          of: chipFinder,
          matching: find.byIcon(SolarIconsOutline.camera),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: chipFinder,
          matching: find.byIcon(SolarIconsOutline.altArrowUp),
        ),
        findsOneWidget,
      );

      // Chip pengalih bersifat penanda visual non-interaktif; usap ke atas pada tombol utama -> beralih ke kamera
      await tester.tap(chipFinder);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: chipFinder,
          matching: find.byIcon(SolarIconsOutline.camera),
        ),
        findsOneWidget,
      );
      await tester.drag(
        find.byKey(const ValueKey('pixel_composer_action_btn')),
        const Offset(0, -60),
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: chipFinder,
          matching: find.byIcon(SolarIconsOutline.microphone),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('pixel_composer_action_btn')),
        findsOneWidget,
      );
    }
  });

  testWidgets('pesan_dihapus_abu_abu_bentuk_ikut_tema', (tester) async {
    final now = DateTime.utc(2026, 12, 18, 10, 0);
    final cases = <(ChatThemePreference, BubbleShapeType, BubbleTailType)>[
      (
        const ChatThemePreference(),
        BubbleShapeType.roundedPill,
        BubbleTailType.swoopTop,
      ),
      (
        ChatThemePreference.mecha,
        BubbleShapeType.mechaChamfered,
        BubbleTailType.mechaChamfer,
      ),
      (
        ChatThemePreference.pixel,
        BubbleShapeType.pixelSteppedVoxel,
        BubbleTailType.pixelVoxelBottom,
      ),
      (
        ChatThemePreference.comic,
        BubbleShapeType.comicBox,
        BubbleTailType.comicBeakBottom,
      ),
    ];

    final leakedPresetColors = <Color>{
      PixelThemeTokens.terracotta,
      PixelThemeTokens.plum,
      PixelThemeTokens.peach,
      PixelThemeTokens.sage,
      MechaThemeTokens.redAccent,
      MechaThemeTokens.navy,
      AppColors.blue,
    };

    for (final entry in cases) {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        for (final isMe in [false, true]) {
          final deletedMsg = Message(
            id: 'del-${entry.$1.preset.name}-${brightness.name}-$isMe',
            roomId: 'room-1',
            senderId: isMe ? 'me' : 'other',
            content: '',
            type: MessageType.text,
            isDeleted: true,
            createdAt: now,
            updatedAt: now,
          );

          await tester.pumpWidget(
            _wrap(
              pref: entry.$1,
              brightness: brightness,
              child: ChatBubble(message: deletedMsg, isMe: isMe),
            ),
          );
          await tester.pump();

          final containerFinder = find.byType(ThemedBubbleContainer);
          expect(containerFinder, findsOneWidget);
          final container = tester.widget<ThemedBubbleContainer>(
            containerFinder,
          );
          final ctx = tester.element(containerFinder);

          expect(container.spec.isDeleted, isTrue);
          expect(container.spec.shapeType, entry.$2);
          expect(container.spec.tailType, entry.$3);
          expect(
            container.spec.backgroundColor,
            MekaarColors.surface3Of(ctx),
          );
          expect(container.spec.gradient, isNull);
          expect(container.spec.boxShadow, isNull);
          expect(container.spec.textColor, MekaarColors.textMutedOf(ctx));

          expect(
            leakedPresetColors.contains(container.spec.backgroundColor),
            isFalse,
          );
          expect(
            leakedPresetColors.contains(container.spec.border?.top.color),
            isFalse,
          );
          expect(
            leakedPresetColors.contains(container.spec.textColor),
            isFalse,
          );
          if (container.spec.voxelBevel != null) {
            expect(
              leakedPresetColors.contains(
                container.spec.voxelBevel!.highlightColor,
              ),
              isFalse,
            );
            expect(
              leakedPresetColors.contains(
                container.spec.voxelBevel!.shadowColor,
              ),
              isFalse,
            );
          }
        }
      }
    }
  });
}
