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

  group('ChatThemeSettingsScreen proportions & camera chips', () {
    testWidgets('full screen mode shows Layar Penuh chip, single-line short bubbles, and no Zoom Gelembung', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(wrapScreen(const ChatThemeSettingsScreen()));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Layar Penuh'), findsOneWidget);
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
        final renderText = tester.renderObject(textFinder);
        final box = renderText as RenderBox;
        // Pada kanvas internal 300 dp, teks 1 baris harus pendek (< 240 dp)
        // dan tingginya tidak melompat ke 2+ baris (> 32 dp).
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

    testWidgets('camera mode switches across tabs, preset, reset, and survives rapid interleaving', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(wrapScreen(const ChatThemeSettingsScreen()));
      await tester.pumpAndSettle();

      // Awal: tab Bentuk aktif di panel tapi kamera bawaan Layar Penuh
      expect(find.text('Layar Penuh'), findsOneWidget);

      // Pindah ke tab Warna → Fokus Gelembung
      await tester.tap(find.text('Warna'));
      await tester.pumpAndSettle();
      expect(find.text('Fokus Gelembung'), findsOneWidget);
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
      expect(find.text('Layar Penuh'), findsOneWidget);
      expect(
        tester.widget<AnimatedScale>(
          find.byKey(MekaarPreviewCameraTransform.transformKey),
        ).scale,
        equals(1.0),
      );

      // Kembali ke Bentuk lalu resize saat zoom aktif → tetap utuh, nol overflow
      await tester.tap(find.text('Bentuk'));
      await tester.pumpAndSettle();
      expect(find.text('Fokus Gelembung'), findsOneWidget);
      tester.view.physicalSize = const Size(360, 740);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Fokus Gelembung'), findsOneWidget);

      // Reset → kembali ke Layar Penuh
      await tester.ensureVisible(find.text('Reset ke Mekaar (default)'));
      await tester.tap(find.text('Reset ke Mekaar (default)'));
      await tester.pumpAndSettle();
      expect(find.text('Layar Penuh'), findsOneWidget);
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

  group('Persistent two-column layout on 360dp and 320dp (zero overflow)', () {
    for (final size in <Size>[const Size(360, 740), const Size(320, 640)]) {
      testWidgets('ThemeSettingsScreen stays two-column without overflow at ${size.width.toInt()}dp', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(wrapScreen(const ThemeSettingsScreen()));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final mockupRect =
            tester.getRect(find.byKey(MekaarPhoneMockup.frameKey));
        expect(mockupRect.width, closeTo(136.0, 0.5));
        expect(mockupRect.left, greaterThan(size.width * 0.45));
        expect(find.text('Layar Penuh'), findsOneWidget);
      });

      testWidgets('ChatThemeSettingsScreen stays two-column without overflow across all tabs at ${size.width.toInt()}dp', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(wrapScreen(const ChatThemeSettingsScreen()));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final mockupRect =
            tester.getRect(find.byKey(MekaarPhoneMockup.frameKey));
        expect(mockupRect.width, closeTo(136.0, 0.5));
        expect(mockupRect.left, greaterThan(size.width * 0.45));

        for (final tab in <String>['Warna', 'Font', 'Wallpaper', 'Bentuk']) {
          await tester.ensureVisible(find.text(tab));
          await tester.tap(find.text(tab));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: 'Overflow di tab $tab (${size.width}dp)');
        }
      });
    }

    testWidgets('ThemeSettingsScreen stacks below explicit 280dp threshold (260dp)', (tester) async {
      tester.view.physicalSize = const Size(260, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(wrapScreen(const ThemeSettingsScreen()));
      await tester.pumpAndSettle();

      final mockupRect =
          tester.getRect(find.byKey(MekaarPhoneMockup.frameKey));
      final modeHeaderRect = tester.getRect(find.text('Mode Tema'));
      expect(mockupRect.bottom, lessThanOrEqualTo(modeHeaderRect.top));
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
