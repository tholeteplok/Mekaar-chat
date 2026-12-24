import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/theme_preference.dart';
import 'package:mekaar_chat/core/providers/theme_provider.dart';
import 'package:mekaar_chat/core/providers/time_tick_provider.dart';
import 'package:mekaar_chat/core/widgets/mekaar_phone_mockup.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';
import 'package:mekaar_chat/features/settings/screens/chat_theme_settings_screen.dart';
import 'package:mekaar_chat/features/settings/screens/theme_settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Widget wrapScreen(Widget child, {Brightness brightness = Brightness.light}) {
    return ProviderScope(
      overrides: [
        timeTickProvider.overrideWith(
          (ref) => Stream<DateTime>.value(DateTime.utc(2026, 12, 24, 12, 0)),
        ),
      ],
      child: MaterialApp(
        theme: ThemeData(brightness: brightness),
        home: child,
      ),
    );
  }

  group('ChatThemeSettingsScreen proportions & camera zoom (no mode chips)', () {
    testWidgets('full screen mode uses single-line short bubbles and hides literal camera chips', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(wrapScreen(const ChatThemeSettingsScreen()));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Layar Penuh'), findsNothing);
      expect(find.text('Fokus Gelembung'), findsNothing);
      expect(find.textContaining('Zoom Gelembung'), findsNothing);

      final cameraAnim = tester.widget<AnimatedScale>(
        find.byKey(MekaarPreviewCameraTransform.transformKey),
      );
      expect(cameraAnim.scale, equals(1.0));

      final internalWidth =
          tester.getSize(find.byKey(MekaarPhoneMockup.internalCanvasKey)).width;
      expect(internalWidth, closeTo(300.0, 0.5));

      for (final sample in <String>['Aman terkendali?', 'Aman! Rute aktif']) {
        final textFinder = find.text(sample);
        expect(textFinder, findsOneWidget);
        final box = tester.renderObject(textFinder) as RenderBox;
        expect(box.size.width, lessThan(240.0), reason: '$sample terlalu lebar');
        expect(box.size.height, lessThan(32.0), reason: '$sample patah multi-baris');
      }

      for (final bubbleKey in <Key>[
        const ValueKey('mockup_incoming_bubble'),
        const ValueKey('mockup_outgoing_bubble'),
      ]) {
        final bubbleWidth = tester.getSize(find.byKey(bubbleKey)).width;
        expect(
          bubbleWidth,
          lessThan(internalWidth * 0.85),
          reason: 'Bubble $bubbleKey tidak boleh memenuhi lebar viewport',
        );
      }
    });

    testWidgets('camera zoom transitions visually across tabs, reset, and rapid interleaving', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(wrapScreen(const ChatThemeSettingsScreen()));
      await tester.pumpAndSettle();

      expect(
        tester.widget<AnimatedScale>(
          find.byKey(MekaarPreviewCameraTransform.transformKey),
        ).scale,
        equals(1.0),
      );

      // Pindah ke tab Warna → mockup zoom (tanpa chip mode kamera)
      await tester.tap(find.text('Warna'));
      await tester.pumpAndSettle();
      expect(find.text('Fokus Gelembung'), findsNothing);
      expect(find.text('Layar Penuh'), findsNothing);
      expect(
        tester.widget<AnimatedScale>(
          find.byKey(MekaarPreviewCameraTransform.transformKey),
        ).scale,
        greaterThan(1.0),
      );

      // Interleaving: pindah cepat Font -> Wallpaper sebelum transisi selesai
      await tester.tap(find.text('Font'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('Wallpaper'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<AnimatedScale>(
          find.byKey(MekaarPreviewCameraTransform.transformKey),
        ).scale,
        equals(1.0),
      );

      // Kembali ke Bentuk lalu resize saat zoom aktif → tetap utuh, nol overflow
      await tester.tap(find.text('Bentuk'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<AnimatedScale>(
          find.byKey(MekaarPreviewCameraTransform.transformKey),
        ).scale,
        greaterThan(1.0),
      );
      tester.view.physicalSize = const Size(360, 740);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // Reset → kembali ke skala layar penuh
      await tester.ensureVisible(find.text('Reset ke Mekaar (default)'));
      await tester.tap(find.text('Reset ke Mekaar (default)'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<AnimatedScale>(
          find.byKey(MekaarPreviewCameraTransform.transformKey),
        ).scale,
        equals(1.0),
      );
    });

    testWidgets('applyPreset clears all customizations including font and custom setters mark custom', (tester) async {
      final notifier = ChatThemeNotifier();
      await tester.pump();
      await notifier.setBubbleStyle(ChatBubbleStyle.pixelGardenStyle);
      await notifier.setWallpaper(WallpaperType.comicHalftone);
      await notifier.setCustomFontFamily('Fredoka');
      await notifier.setCustomOutgoingColors(color1: '#FF0000', color2: '#00FF00');
      await notifier.setTextScale(1.3);

      final custom = notifier.state.value!;
      expect(custom.preset, ChatThemePreset.custom);
      expect(custom.customFontFamily, 'Fredoka');
      expect(custom.useCustomBubbleColors, isTrue);
      expect(custom.textScale, closeTo(1.3, 0.001));

      await notifier.applyPreset(ChatThemePreset.eco);
      final reset = notifier.state.value!;
      expect(reset.preset, ChatThemePreset.eco);
      expect(reset.bubbleStyle, ChatThemePreference.eco.bubbleStyle);
      expect(reset.wallpaperType, ChatThemePreference.eco.wallpaperType);
      expect(reset.customFontFamily, isNull);
      expect(reset.useCustomBubbleColors, isFalse);
      expect(reset.textScale, closeTo(1.0, 0.001));
    });
  });

  group('Restored 9118267a responsive layout (<600dp top card, >=600dp two-column)', () {
    for (final size in <Size>[const Size(360, 740), const Size(320, 640)]) {
      testWidgets('ThemeSettingsScreen shows top preview card above full-width controls at ${size.width.toInt()}dp', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(wrapScreen(const ThemeSettingsScreen()));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final mockupRect =
            tester.getRect(find.byKey(MekaarPhoneMockup.frameKey));
        final modeHeaderRect = tester.getRect(find.text('Mode Tema'));
        expect(mockupRect.width, closeTo(136.0, 0.5));
        expect(mockupRect.bottom, lessThanOrEqualTo(modeHeaderRect.top));
        expect(find.text('Layar Penuh'), findsNothing);
      });

      testWidgets('ChatThemeSettingsScreen shows top preview card above full-width tabs without overflow at ${size.width.toInt()}dp', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(wrapScreen(const ChatThemeSettingsScreen()));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final mockupRect =
            tester.getRect(find.byKey(MekaarPhoneMockup.frameKey));
        final presetHeaderRect = tester.getRect(find.text('Preset Tema'));
        expect(mockupRect.width, closeTo(136.0, 0.5));
        expect(mockupRect.bottom, lessThanOrEqualTo(presetHeaderRect.top));

        for (final tab in <String>['Warna', 'Font', 'Wallpaper', 'Bentuk']) {
          await tester.ensureVisible(find.text(tab));
          await tester.tap(find.text(tab));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: 'Overflow di tab $tab (${size.width}dp)');
        }
      });
    }

    testWidgets('Both screens use two-column layout at 720dp (>= 600dp breakpoint)', (tester) async {
      tester.view.physicalSize = const Size(720, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(wrapScreen(const ThemeSettingsScreen()));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final globalMockupRect =
          tester.getRect(find.byKey(MekaarPhoneMockup.frameKey));
      expect(globalMockupRect.left, greaterThan(400.0));

      await tester.pumpWidget(wrapScreen(const ChatThemeSettingsScreen()));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final chatMockupRect =
          tester.getRect(find.byKey(MekaarPhoneMockup.frameKey));
      expect(chatMockupRect.left, greaterThan(400.0));
    });

    testWidgets('ThemeSettingsScreen mockup updates immediately on light/dark mode switch', (tester) async {
      final container = ProviderContainer(
        overrides: [
          timeTickProvider.overrideWith(
            (ref) => Stream<DateTime>.value(DateTime.utc(2026, 12, 24, 12, 0)),
          ),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: ThemeSettingsScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await container
          .read(themePreferenceProvider.notifier)
          .setPreference(ThemePreference.light);
      await tester.pumpAndSettle();

      var viewportBox = tester.widget<AnimatedContainer>(
        find.descendant(
          of: find.byKey(MekaarPhoneMockup.viewportKey),
          matching: find.byType(AnimatedContainer),
        ),
      );
      expect(
        (viewportBox.decoration as BoxDecoration?)?.color,
        equals(AppColors.lightBlue),
      );

      await container
          .read(themePreferenceProvider.notifier)
          .setPreference(ThemePreference.dark);
      await tester.pumpAndSettle();

      viewportBox = tester.widget<AnimatedContainer>(
        find.descendant(
          of: find.byKey(MekaarPhoneMockup.viewportKey),
          matching: find.byType(AnimatedContainer),
        ),
      );
      expect(
        (viewportBox.decoration as BoxDecoration?)?.color,
        equals(AppColors.darkBlue),
      );
    });
  });
}
