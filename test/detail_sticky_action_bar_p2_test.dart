import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/widgets/mekaar_detail_pull_avatar_header.dart';
import 'package:mekaar_chat/core/widgets/mekaar_detail_sticky_action_bar.dart';
import 'package:mekaar_chat/core/widgets/mekaar_glass_blur_container.dart';
import 'package:mekaar_chat/core/widgets/mekaar_scaffold.dart';
import 'package:solar_icons/solar_icons.dart';

void main() {
  Widget buildRealScaffold({
    required ThemeData theme,
    required String title,
    required List<MekaarDetailActionItem> items,
    List<Widget>? topBarActions,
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
                displayName: 'Budi Santoso',
                subtitle: '@budi',
                avatarInitial: 'B',
                topBarActions: topBarActions,
                actionItems: items,
                bodySlivers: [
                  SliverList(
                    delegate: SliverChildBuilderDelegate(
                      (_, index) => ListTile(title: Text('Item Detail $index')),
                      childCount: 40,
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

  group('P1 — Sticky Aksi Detail di Bawah Header (Scaffold Asli)', () {
    final configs = <String, List<String>>{
      'Info Kontak': ['Obrolan', 'Panggilan', 'Video', 'Sembunyikan'],
      'Detail Guardian': ['Obrolan', 'Panggilan', 'Lacak GPS', 'Tukar Posisi'],
      'Info Grup': ['Cari', 'Bisukan', 'Tambah', 'Privasi'],
    };

    for (final entry in configs.entries) {
      testWidgets(
        '${entry.key}: sesudah scroll jauh y aksi == bawah header (tidak tertutup) & ketuk bekerja',
        (tester) async {
          tester.view.physicalSize = const Size(360, 800);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final tapped = <String>[];
          final items = [
            for (final label in entry.value)
              MekaarDetailActionItem(
                icon: SolarIconsOutline.chatRoundDots,
                label: label,
                onTap: () => tapped.add(label),
              ),
          ];

          await tester.pumpWidget(
            buildRealScaffold(
              theme: MekaarTheme.lightTheme(),
              title: entry.key,
              items: items,
              topBarActions: entry.key == 'Detail Guardian'
                  ? [
                      IconButton(
                        tooltip: 'Menu Opsi Guardian',
                        icon: const Icon(SolarIconsOutline.menuDotsCircle),
                        onPressed: () {},
                      ),
                    ]
                  : null,
            ),
          );
          await tester.pumpAndSettle();

          expect(find.byType(MekaarGlassBlurContainer), findsWidgets);
          expect(find.byType(BackdropFilter), findsWidgets);

          final topBarFinder = find.byKey(
            const ValueKey('detail_pinned_top_bar'),
          );
          expect(topBarFinder, findsOneWidget);

          // Scroll jauh ke bawah sehingga avatar/nama tergulung ke atas
          await tester.drag(
            find.byType(CustomScrollView),
            const Offset(0, -600),
          );
          await tester.pumpAndSettle();

          expect(find.text('Budi Santoso'), findsNothing);

          // Geometri kritis: top baris aksi == bottom header pinned (tidak tertutup y=0)
          final topBarRect = tester.getRect(topBarFinder);
          final barRect = tester.getRect(
            find.byType(MekaarDetailStickyActionBar),
          );
          expect(topBarRect.top, closeTo(0.0, 0.5));
          expect(topBarRect.bottom, greaterThanOrEqualTo(55.0));
          expect(barRect.top, closeTo(topBarRect.bottom, 1.0));
          expect(barRect.bottom, lessThanOrEqualTo(800.0));

          for (final label in entry.value) {
            final btnFinder = find.text(label);
            expect(btnFinder, findsOneWidget);
            final btnRect = tester.getRect(
              find.ancestor(
                of: btnFinder,
                matching: find.byType(Container),
              ).first,
            );
            expect(btnRect.width, greaterThanOrEqualTo(47.99));
            expect(btnRect.height, greaterThanOrEqualTo(47.99));

            await tester.tap(btnFinder);
            await tester.pump();
          }

          expect(tapped, equals(entry.value));
        },
      );
    }

    testWidgets(
      'Interleaving: scroll bolak-balik, tarik saat di atas, dan rotasi/resize menjaga posisi aksi di bawah header',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        var taps = 0;
        await tester.pumpWidget(
          buildRealScaffold(
            theme: MekaarTheme.darkTheme(),
            title: 'Info Kontak',
            items: [
              MekaarDetailActionItem(
                icon: SolarIconsOutline.chatRoundDots,
                label: 'Obrolan',
                onTap: () => taps++,
              ),
              MekaarDetailActionItem(
                icon: SolarIconsOutline.phone,
                label: 'Panggilan',
                onTap: () {},
              ),
              MekaarDetailActionItem(
                icon: SolarIconsOutline.videocamera,
                label: 'Video',
                onTap: () {},
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();

        // Scroll turun -> lengket tepat di bawah header
        await tester.drag(find.byType(CustomScrollView), const Offset(0, -500));
        await tester.pumpAndSettle();
        var topBarRect = tester.getRect(
          find.byKey(const ValueKey('detail_pinned_top_bar')),
        );
        var barRect = tester.getRect(find.byType(MekaarDetailStickyActionBar));
        expect(barRect.top, closeTo(topBarRect.bottom, 1.0));

        // Scroll kembali ke atas -> avatar ringkas 88dp kembali
        await tester.drag(find.byType(CustomScrollView), const Offset(0, 500));
        await tester.pumpAndSettle();
        expect(
          tester
              .getSize(find.byKey(const ValueKey('detail_pull_avatar_surface')))
              .width,
          closeTo(88.0, 0.5),
        );

        // Tarik ke bawah -> avatar 1:1 lebar penuh (360)
        await tester.drag(find.byType(CustomScrollView), const Offset(0, 140));
        await tester.pumpAndSettle();
        expect(
          tester
              .getSize(find.byKey(const ValueKey('detail_pull_avatar_surface')))
              .width,
          closeTo(360.0, 0.5),
        );

        // Tutup avatar lalu rotasi ke landscape 800x360 & scroll turun lagi
        await tester.tap(find.byTooltip('Kembali'));
        await tester.pumpAndSettle();
        tester.view.physicalSize = const Size(800, 360);
        await tester.pumpAndSettle();

        await tester.drag(find.byType(CustomScrollView), const Offset(0, -400));
        await tester.pumpAndSettle();
        topBarRect = tester.getRect(
          find.byKey(const ValueKey('detail_pinned_top_bar')),
        );
        barRect = tester.getRect(find.byType(MekaarDetailStickyActionBar));
        expect(barRect.top, closeTo(topBarRect.bottom, 1.0));

        await tester.tap(find.text('Obrolan'));
        await tester.pump();
        expect(taps, 1);
      },
    );

    testWidgets('bebas overflow pada TextScaler 2.0x (terang & gelap)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      for (final theme in [MekaarTheme.lightTheme(), MekaarTheme.darkTheme()]) {
        await tester.pumpWidget(
          buildRealScaffold(
            theme: theme,
            title: 'Info Kontak',
            textScale: 2.0,
            items: [
              for (final label in [
                'Obrolan',
                'Panggilan',
                'Video',
                'Sembunyikan',
              ])
                MekaarDetailActionItem(
                  icon: SolarIconsOutline.chatRoundDots,
                  label: label,
                  onTap: () {},
                ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
    });

    test('ketiga layar detail memakai MekaarDetailPullAvatarScaffold tanpa _buildActionHubItem', () {
      for (final path in [
        'lib/features/chat/screens/contact_settings_screen.dart',
        'lib/features/guardian/screens/guardian_detail_screen.dart',
        'lib/features/chat/screens/group_details_screen.dart',
      ]) {
        final src = File(path).readAsStringSync();
        expect(src, contains('MekaarDetailPullAvatarScaffold'));
        expect(src, isNot(contains('_buildActionHubItem')));
      }
    });
  });
}
