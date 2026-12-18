import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/theme/chat_preset_resolver.dart';
import 'package:mekaar_chat/core/widgets/animations.dart';
import 'package:mekaar_chat/core/widgets/mekaar_bottom_nav.dart';
import 'package:mekaar_chat/core/widgets/mekaar_bottom_sheet.dart';
import 'package:mekaar_chat/core/widgets/mekaar_snackbar.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:solar_icons/solar_icons.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;

  group('Gelombang 4B-1 — AK-14 Locale Framework id_ID', () {
    test('pubspec.yaml & lib/app.dart mengonfigurasi flutter_localizations id_ID', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(pubspec, contains('flutter_localizations:'));
      expect(pubspec, contains('intl:'));

      final appSrc = File('lib/app.dart').readAsStringSync();
      expect(appSrc, contains("Locale('id', 'ID')"));
      expect(appSrc, contains('GlobalMaterialLocalizations.delegate'));
      expect(appSrc, contains('GlobalWidgetsLocalizations.delegate'));
      expect(appSrc, contains('GlobalCupertinoLocalizations.delegate'));
    });

    testWidgets('MaterialApp dengan Locale(id, ID) melokalkan tooltip Material ke bahasa Indonesia', (
      tester,
    ) async {
      String? backTooltip;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('id', 'ID'),
          supportedLocales: const [Locale('id', 'ID'), Locale('en', 'US')],
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: Builder(
            builder: (context) {
              backTooltip = MaterialLocalizations.of(context).backButtonTooltip;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(backTooltip, equals('Kembali'));
    });
  });

  group('Gelombang 4B-1 — AK-06 Kontras Tinta WCAG AA & Matriks Preset Bubble', () {
    test('contrastRatio & pickContrastingInk memilih tinta dengan rasio terburuk terbaik', () {
      // Latar terang / pastel cyan (#38BDF8): darkBlue lulus jauh di atas putih
      final cyanInk = MekaarColors.pickContrastingInk(MekaarColors.cyan);
      expect(cyanInk, equals(AppColors.darkBlue));
      expect(
        MekaarColors.contrastRatio(cyanInk, MekaarColors.cyan),
        greaterThanOrEqualTo(4.5),
      );

      // Latar biru brand (#2563EB): putih lulus >= 4.5:1
      final blueInk = MekaarColors.pickContrastingInk(AppColors.blue);
      expect(blueInk, equals(Colors.white));
      expect(
        MekaarColors.contrastRatio(blueInk, AppColors.blue),
        greaterThanOrEqualTo(4.5),
      );

      // Gradien dengan satu ujung gelap dan satu ujung terang pastel (#1E3A8A -> #93C5FD):
      // harus mengevaluasi rasio terburuk terhadap KEDUA ujung gradien.
      final gradInk = MekaarColors.pickContrastingInk(
        const Color(0xFF1E3A8A),
        const Color(0xFF93C5FD),
      );
      expect(
        MekaarColors.contrastRatio(gradInk, const Color(0xFF93C5FD)),
        greaterThanOrEqualTo(MekaarColors.contrastRatio(Colors.white, const Color(0xFF93C5FD))),
      );
    });

    testWidgets('Matriks lengkap ChatThemePreset x terang/gelap x isMe memenuhi WCAG AA >= 4.5:1', (
      tester,
    ) async {
      final failures = <String>[];

      for (final isDark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('wave4b1_matrix_$isDark'),
            theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
            home: Builder(
              builder: (context) {
                final glassSurface = isDark
                    ? const Color(0xFF060B12)
                    : const Color(0xFFEAEFF5);

                for (final preset in ChatThemePreset.values) {
                  for (final isMe in [true, false]) {
                    final spec = ChatPresetResolver.getBubbleSpec(
                      ChatThemePreference(preset: preset),
                      context,
                      isMe: isMe,
                    );
                    final bgCandidates = spec.gradient != null
                        ? spec.gradient!.colors
                        : <Color>[spec.backgroundColor];

                    for (final rawBg in bgCandidates) {
                      final effectiveBg = rawBg.a < 1.0
                          ? Color.alphaBlend(rawBg, glassSurface)
                          : rawBg;
                      final ratio = MekaarColors.contrastRatio(
                        spec.textColor,
                        effectiveBg,
                      );
                      if (ratio < 4.5) {
                        failures.add(
                          '${preset.name} (isDark=$isDark, isMe=$isMe): '
                          'ratio=${ratio.toStringAsFixed(2)} '
                          'fg=${spec.textColor} bg=$effectiveBg',
                        );
                      }
                    }
                  }
                }
                return const SizedBox.shrink();
              },
            ),
          ),
        );
      }

      expect(
        failures,
        isEmpty,
        reason: 'Semua preset bubble wajib mencapai WCAG AA >= 4.5:1:\n${failures.join('\n')}',
      );

      // Verifikasi perbaikan kontras warna kustom + header pixel
      final resolverSrc = File('lib/core/theme/chat_preset_resolver.dart').readAsStringSync();
      expect(resolverSrc, contains('MekaarColors.ensureContrastGradient'));
      expect(resolverSrc, contains('MekaarColors.pickContrastingInk('));
      expect(resolverSrc, isNot(contains('computeLuminance() < 0.45')));
    });
  });

  group('Gelombang 4B-1 — AK-05 Navigasi Bawah', () {
    testWidgets('MekaarBottomNav tahan textScale 2.0 tanpa FittedBox, bebas overflow, & label tunggal semantik', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        for (final isDark in [false, true]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
              home: MediaQuery(
                data: const MediaQueryData(
                  size: Size(390, 844),
                  textScaler: TextScaler.linear(2.0),
                ),
                child: Scaffold(
                  bottomNavigationBar: MekaarBottomNav(
                    currentIndex: 0,
                    onTap: (_) {},
                    items: const [
                      MekaarNavItem(
                        label: 'Chat',
                        activeIcon: SolarIconsBold.chatRoundDots,
                        inactiveIcon: SolarIconsOutline.chatRoundDots,
                        unreadCount: 5,
                      ),
                      MekaarNavItem(
                        label: 'Guardian',
                        activeIcon: SolarIconsBold.shieldCheck,
                        inactiveIcon: SolarIconsOutline.shieldCheck,
                      ),
                      MekaarNavItem(
                        label: 'Profil',
                        activeIcon: SolarIconsBold.user,
                        inactiveIcon: SolarIconsOutline.user,
                      ),
                    ],
                  ),
                  body: const SizedBox.shrink(),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(tester.takeException(), isNull);
          expect(
            find.bySemanticsLabel('Chat, 5 belum dibaca'),
            findsOneWidget,
          );
        }
      } finally {
        handle.dispose();
      }
    });
  });

  group('Gelombang 4B-1 — AK-13 Dialog & Bottom Sheet, AK-12 Snackbar, AK-15 Keyboard', () {
    testWidgets('AK-13: errorTextOf lulus kontras >= 4.5:1 di tema terang & gelap', (tester) async {
      double? lightRatio;
      double? darkRatio;

      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.lightTheme(),
          home: Builder(
            builder: (ctx) {
              lightRatio = MekaarColors.contrastRatio(
                MekaarColors.errorTextOf(ctx),
                AppColors.cardLight,
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('dark_app'),
          theme: MekaarTheme.darkTheme(),
          home: Builder(
            builder: (ctx) {
              darkRatio = MekaarColors.contrastRatio(
                MekaarColors.errorTextOf(ctx),
                MekaarColors.cardDark,
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      expect(lightRatio, greaterThanOrEqualTo(4.5));
      expect(darkRatio, greaterThanOrEqualTo(4.5));

      final dialogSrc = File('lib/core/widgets/mekaar_dialog.dart').readAsStringSync();
      expect(dialogSrc, contains('MekaarColors.textOnTeal'));
      expect(dialogSrc, contains('MekaarColors.errorTextOf(context)'));
    });

    testWidgets('AK-13: MekaarBottomSheet memiliki header semantics & tombol Tutup berlabel', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    MekaarBottomSheet.show<void>(
                      context: context,
                      title: 'Pengaturan Privasi',
                      builder: (_) => const Text('Isi pengaturan'),
                    );
                  },
                  child: const Text('Buka Sheet'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Buka Sheet'));
        await tester.pumpAndSettle();

        expect(find.text('Pengaturan Privasi'), findsOneWidget);
        final headerNode = tester.getSemantics(find.text('Pengaturan Privasi'));
        expect(headerNode.flagsCollection.isHeader, isTrue);

        final closeBtn = find.byTooltip('Tutup');
        expect(closeBtn, findsOneWidget);
        await tester.tap(closeBtn);
        await tester.pumpAndSettle();

        expect(find.text('Pengaturan Privasi'), findsNothing);
      } finally {
        handle.dispose();
      }
    });

    test('AK-12: Durasi minimum MekaarSnackbar memenuhi standar aksesibilitas', () {
      expect(
        MekaarSnackbar.defaultShortDuration,
        greaterThanOrEqualTo(const Duration(milliseconds: 3500)),
      );
      expect(
        MekaarSnackbar.defaultLongDuration,
        greaterThanOrEqualTo(const Duration(seconds: 5)),
      );
      expect(
        MekaarSnackbar.defaultUndoDuration,
        greaterThanOrEqualTo(const Duration(seconds: 6)),
      );
    });

    testWidgets('AK-15: PressableScale dapat difokus via Tab dan diaktifkan dengan Enter/Space', (
      tester,
    ) async {
      var tapCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.lightTheme(),
          home: Scaffold(
            body: Center(
              child: PressableScale(
                onTap: () => tapCount++,
                child: const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('Kartu Aksi'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();

      expect(tapCount, equals(2));
    });
  });
}
