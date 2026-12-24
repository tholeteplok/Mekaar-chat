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

      // 2A: Default preset Mekaar Core menampilkan nama preset + 4 chip resep aktif
      expect(find.text('Mekaar Core'), findsWidgets);
      expect(find.text('Modern Pill'), findsOneWidget);
      expect(find.text('Biru / Putih'), findsOneWidget);
      expect(find.text('Plus Jakarta Sans'), findsOneWidget);
      expect(find.text('Clean'), findsOneWidget);
    });

    testWidgets('preset & custom chips reflect active recipe and zoomed bubbles never clip horizontally', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(wrapScreen(const ChatThemeSettingsScreen()));
      await tester.pumpAndSettle();

      // Pindah ke tab Warna → zoom seluruh mockup ponsel
      await tester.tap(find.text('Warna'));
      await tester.pumpAndSettle();

      final clipRect390 =
          tester.getRect(find.byKey(const ValueKey('chat_preview_mockup_clip')));
      final frameRect390 =
          tester.getRect(find.byKey(MekaarPhoneMockup.frameKey));
      expect(frameRect390.top, lessThan(clipRect390.top));
      expect(frameRect390.bottom, greaterThan(clipRect390.bottom));
      for (final bubbleKey in <Key>[
        const ValueKey('mockup_incoming_bubble'),
        const ValueKey('mockup_outgoing_bubble'),
      ]) {
        final bubbleRect = tester.getRect(find.byKey(bubbleKey));
        expect(
          bubbleRect.left,
          greaterThanOrEqualTo(clipRect390.left - 0.5),
          reason: '$bubbleKey terpotong di sisi kiri saat zoom',
        );
        expect(
          bubbleRect.right,
          lessThanOrEqualTo(clipRect390.right + 0.5),
          reason: '$bubbleKey terpotong di sisi kanan saat zoom',
        );
      }

      // Pilih swatch warna custom → badge Kustom Aktif + chip Warna Kustom muncul
      final swatchFinder = find.bySemanticsLabel('Pilih warna gelembung #38BDF8');
      await tester.ensureVisible(swatchFinder);
      await tester.pumpAndSettle();
      await tester.tap(swatchFinder);
      await tester.pumpAndSettle();
      expect(find.text('Kustom Aktif'), findsOneWidget);
      expect(find.text('Warna Kustom'), findsOneWidget);
      expect(find.text('Modern Pill'), findsOneWidget);

      // Pilih preset Comic Art → chip kembali mengikuti preset penuh
      await tester.ensureVisible(find.text('Comic Art'));
      await tester.tap(find.text('Comic Art'));
      await tester.pumpAndSettle();
      expect(find.text('Preset Aktif'), findsOneWidget);
      expect(find.text('Comic Ink'), findsOneWidget);
      expect(find.text('Kuning / Putih'), findsOneWidget);
      expect(find.text('Comic Halftone'), findsOneWidget);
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
        // Bagian yang disilang (Tampilan/Privasi/Notifikasi) telah dihapus & FAB ada
        expect(find.text('Tampilan'), findsNothing);
        expect(find.text('Privasi'), findsNothing);
        expect(find.text('Notifikasi'), findsNothing);
        expect(find.byKey(const ValueKey('mockup_chat_list_fab')), findsOneWidget);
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
          if (tab == 'Warna') {
            final clipRect = tester
                .getRect(find.byKey(const ValueKey('chat_preview_mockup_clip')));
            for (final bubbleKey in <Key>[
              const ValueKey('mockup_incoming_bubble'),
              const ValueKey('mockup_outgoing_bubble'),
            ]) {
              final bubbleRect = tester.getRect(find.byKey(bubbleKey));
              expect(
                bubbleRect.left,
                greaterThanOrEqualTo(clipRect.left - 0.5),
                reason: '$bubbleKey terpotong kiri di ${size.width}dp',
              );
              expect(
                bubbleRect.right,
                lessThanOrEqualTo(clipRect.right + 0.5),
                reason: '$bubbleKey terpotong kanan di ${size.width}dp',
              );
            }
          }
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
