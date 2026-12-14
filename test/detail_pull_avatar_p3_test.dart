import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/widgets/mekaar_detail_pull_avatar_header.dart';
import 'package:mekaar_chat/core/widgets/mekaar_detail_sticky_action_bar.dart';
import 'package:mekaar_chat/core/widgets/mekaar_scaffold.dart';
import 'package:solar_icons/solar_icons.dart';

void main() {
  Widget buildPullHarness({
    required ThemeData theme,
    required String title,
    required String displayName,
    String? subtitle,
    String? imageUrl,
    List<Widget>? topBarActions,
    Brightness? avatarBrightnessOverride,
    double textScale = 1.0,
  }) {
    return ProviderScope(
      child: MaterialApp(
        theme: theme,
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(textScale)),
            child: MekaarScaffold(
              flat: true,
              body: MekaarDetailPullAvatarScaffold(
                title: title,
                displayName: displayName,
                subtitle: subtitle,
                imageUrl: imageUrl,
                avatarBrightnessOverride: avatarBrightnessOverride,
                avatarInitial: displayName[0],
                topBarActions: topBarActions,
                actionItems: const [
                  MekaarDetailActionItem(
                    icon: SolarIconsOutline.chatRoundDots,
                    label: 'Obrolan',
                    onTap: _noop,
                  ),
                  MekaarDetailActionItem(
                    icon: SolarIconsOutline.phone,
                    label: 'Panggilan',
                    onTap: _noop,
                  ),
                  MekaarDetailActionItem(
                    icon: SolarIconsOutline.videocamera,
                    label: 'Video',
                    onTap: _noop,
                  ),
                ],
                bodySlivers: [
                  SliverList(
                    delegate: SliverChildBuilderDelegate(
                      (_, i) => ListTile(title: Text('Baris $i')),
                      childCount: 25,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  group('P3 — Tarik Detail: Avatar Lebar Penuh 1:1', () {
    for (final label in ['Info Kontak', 'Detail Guardian', 'Info Grup']) {
      testWidgets(
        '$label: tarik membuka avatar 1:1 lebar layar penuh, scroll/ketuk kembali mengecil ke 88dp',
        (tester) async {
          tester.view.physicalSize = const Size(360, 800);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          await tester.pumpWidget(
            buildPullHarness(
              theme: MekaarTheme.lightTheme(),
              title: label,
              displayName: 'Budi Santoso',
              subtitle: '@budi · Aktif',
              topBarActions: label == 'Detail Guardian'
                  ? [
                      IconButton(
                        tooltip: 'Menu Opsi Guardian',
                        icon: const Icon(SolarIconsOutline.menuDotsCircle),
                        onPressed: _noop,
                      ),
                    ]
                  : null,
            ),
          );
          await tester.pumpAndSettle();

          final avatarFinder = find.byKey(
            const ValueKey('detail_pull_avatar_surface'),
          );
          expect(avatarFinder, findsOneWidget);

          // Awalnya ringkas 88x88
          final initialSize = tester.getSize(avatarFinder);
          expect(initialSize.width, closeTo(88.0, 0.5));
          expect(initialSize.height, closeTo(88.0, 0.5));

          // Tarik ke bawah melewati ambang -> membesar 1:1 selebar layar (360x360)
          await tester.drag(
            find.byType(CustomScrollView),
            const Offset(0, 140),
          );
          await tester.pumpAndSettle();

          final expandedSize = tester.getSize(avatarFinder);
          expect(expandedSize.width, closeTo(360.0, 0.5));
          expect(expandedSize.height, closeTo(360.0, 0.5));
          expect(find.text('Budi Santoso'), findsOneWidget);
          expect(find.text('@budi · Aktif'), findsOneWidget);
          expect(find.byType(MekaarDetailStickyActionBar), findsOneWidget);

          // Ketuk tombol Kembali -> kembali ringkas 88x88
          await tester.tap(find.byTooltip('Kembali'));
          await tester.pumpAndSettle();

          final collapsedSize = tester.getSize(avatarFinder);
          expect(collapsedSize.width, closeTo(88.0, 0.5));
          expect(collapsedSize.height, closeTo(88.0, 0.5));
        },
      );
    }

    testWidgets(
      'Tanpa foto menampilkan placeholder inisial 1:1 & kontras kontrol adaptif >= 4.5:1 di latar terang/gelap',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        for (final isDark in [false, true]) {
          await tester.pumpWidget(
            buildPullHarness(
              theme: isDark ? MekaarTheme.darkTheme() : MekaarTheme.lightTheme(),
              title: 'Info Kontak',
              displayName: 'Siti Aminah',
              subtitle: '@siti',
              imageUrl: null,
              textScale: 2.0,
            ),
          );
          await tester.pumpAndSettle();

          await tester.drag(
            find.byType(CustomScrollView),
            const Offset(0, 140),
          );
          await tester.pumpAndSettle();

          expect(tester.takeException(), isNull);
          expect(find.text('S'), findsOneWidget);
          final size = tester.getSize(
            find.byKey(const ValueKey('detail_pull_avatar_surface')),
          );
          expect(size.width, closeTo(360.0, 0.5));
          expect(size.height, closeTo(360.0, 0.5));

          // Verifikasi kontras pil frosted tombol kembali terhadap avatar putih & hitam
          final ctx = tester.element(find.byType(MekaarDetailPullAvatarScaffold));
          final frosted = MekaarColors.frostedSurfaceOf(ctx);
          final ink = MekaarColors.textPrimaryOf(ctx);
          for (final avatarBg in [Colors.white, Colors.black]) {
            final composited = MekaarColors.compositeOver(frosted, avatarBg);
            expect(
              MekaarColors.contrastRatio(ink, composited),
              greaterThanOrEqualTo(4.5),
            );
          }
        }
      },
    );

    testWidgets(
      'P3: scrim & tombol adaptif menyesuaikan kecerahan avatar terang vs gelap',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        for (final brightness in [Brightness.light, Brightness.dark]) {
          await tester.pumpWidget(
            buildPullHarness(
              theme: MekaarTheme.lightTheme(),
              title: 'Info Kontak',
              displayName: 'Budi Santoso',
              subtitle: '@budi',
              avatarBrightnessOverride: brightness,
            ),
          );
          await tester.pumpAndSettle();

          await tester.drag(
            find.byType(CustomScrollView),
            const Offset(0, 140),
          );
          await tester.pumpAndSettle();

          final scrimContainer = tester.widget<Container>(
            find.byKey(const ValueKey('detail_pull_avatar_scrim')),
          );
          final grad =
              (scrimContainer.decoration! as BoxDecoration).gradient!
                  as LinearGradient;
          final scrimBottom = grad.colors.last;

          final nameText = tester.widget<Text>(find.text('Budi Santoso'));
          final backIcon = tester.widget<Icon>(
            find.descendant(
              of: find.byTooltip('Kembali'),
              matching: find.byType(Icon),
            ),
          );

          if (brightness == Brightness.light) {
            expect(nameText.style!.color, MekaarColors.nearBlackInk);
            expect(backIcon.color, MekaarColors.nearBlackInk);
            final compositedScrim = MekaarColors.compositeOver(
              scrimBottom,
              Colors.white,
            );
            expect(
              MekaarColors.contrastRatio(nameText.style!.color!, compositedScrim),
              greaterThanOrEqualTo(4.5),
            );
          } else {
            expect(nameText.style!.color, Colors.white);
            expect(backIcon.color, Colors.white);
            final compositedScrim = MekaarColors.compositeOver(
              scrimBottom,
              Colors.black,
            );
            expect(
              MekaarColors.contrastRatio(nameText.style!.color!, compositedScrim),
              greaterThanOrEqualTo(4.5),
            );
          }
        }
      },
    );

    test('WHATSNEW.md mematuhi format & kejujuran rilis', () {
      final lines = File('WHATSNEW.md')
          .readAsLinesSync()
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      expect(lines.length, inInclusiveRange(1, 6));
      final bulletPattern = RegExp(
        r'^- (Fitur baru|Perbaikan|Tampilan|Kecepatan): .+ — .+$',
      );
      for (final line in lines) {
        expect(bulletPattern.hasMatch(line), isTrue, reason: line);
        expect(line, isNot(contains('semua tema')));
        expect(line, isNot(contains('Picture-in-Picture')));
      }
    });

    test('ketiga layar detail memakai MekaarDetailPullAvatarScaffold & Info Grup bebas RefreshIndicator', () {
      for (final path in [
        'lib/features/chat/screens/contact_settings_screen.dart',
        'lib/features/guardian/screens/guardian_detail_screen.dart',
        'lib/features/chat/screens/group_details_screen.dart',
      ]) {
        final src = File(path).readAsStringSync();
        expect(src, contains('MekaarDetailPullAvatarScaffold'));
        if (path.endsWith('group_details_screen.dart')) {
          expect(src, isNot(contains('RefreshIndicator(')));
        }
      }
    });

    testWidgets('avatar pull tidak menyusut saat lepas tarikan', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      await tester.pumpWidget(
        buildPullHarness(
          theme: MekaarTheme.lightTheme(),
          title: 'Info Kontak',
          displayName: 'Budi Santoso',
          subtitle: 'Terakhir dilihat baru saja',
        ),
      );
      await tester.pumpAndSettle();

      final avatarFinder = find.byKey(const Key('detail_pull_avatar_surface'));
      final initialWidth = tester.getSize(avatarFinder).width;
      expect(initialWidth, closeTo(88, 1));

      final gesture = await tester.startGesture(const Offset(180, 320));
      final widthsDuringDrag = <double>[initialWidth];
      for (var i = 0; i < 6; i++) {
        await gesture.moveBy(const Offset(0, 24));
        await tester.pump(const Duration(milliseconds: 16));
        widthsDuringDrag.add(tester.getSize(avatarFinder).width);
      }
      final widthAtRelease = widthsDuringDrag.last;
      expect(widthAtRelease, greaterThan(initialWidth));

      await gesture.up();
      var prevWidth = widthAtRelease;
      for (var i = 0; i < 25; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        final w = tester.getSize(avatarFinder).width;
        expect(
          w,
          greaterThanOrEqualTo(prevWidth - 0.1),
          reason:
              'Lebar avatar menyusut pada frame $i pasca-lepas: $prevWidth -> $w',
        );
        prevWidth = w;
      }

      await tester.pumpAndSettle();
      expect(tester.getSize(avatarFinder).width, closeTo(360, 1));
    });

    testWidgets('tarikan parsial (<48dp) kembali ke 88dp & scroll naik (>24dp) menutup avatar', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      await tester.pumpWidget(
        buildPullHarness(
          theme: MekaarTheme.lightTheme(),
          title: 'Info Kontak',
          displayName: 'Budi Santoso',
        ),
      );
      await tester.pumpAndSettle();

      final avatarFinder = find.byKey(const Key('detail_pull_avatar_surface'));

      // 1. Tarikan parsial (<48dp) -> kembali ke 88dp
      await tester.drag(
        find.byType(CustomScrollView),
        const Offset(0, 28),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(avatarFinder).width, closeTo(88, 1));

      // 2. Tarikan penuh -> 360dp, lalu scroll naik (>24dp) -> kembali ke 88dp
      await tester.drag(
        find.byType(CustomScrollView),
        const Offset(0, 140),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(avatarFinder).width, closeTo(360, 1));

      await tester.drag(
        find.byType(CustomScrollView),
        const Offset(0, -120),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(avatarFinder).width, closeTo(88, 1));
    });
  });
}

void _noop() {}
