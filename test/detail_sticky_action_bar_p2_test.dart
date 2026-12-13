import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/widgets/mekaar_detail_sticky_action_bar.dart';
import 'package:mekaar_chat/core/widgets/mekaar_glass_blur_container.dart';
import 'package:mekaar_chat/core/widgets/mekaar_scaffold.dart';
import 'package:mekaar_chat/core/widgets/mekaar_top_bar.dart';
import 'package:solar_icons/solar_icons.dart';

void main() {
  Widget buildDetailHarness({
    required ThemeData theme,
    required String title,
    required List<MekaarDetailActionItem> items,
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
              appBar: MekaarTopBar(title: title),
              body: CustomScrollView(
                slivers: [
                  const SliverToBoxAdapter(
                    child: SizedBox(
                      height: 180,
                      child: Center(child: Text('Header Profil Ringkas')),
                    ),
                  ),
                  SliverPersistentHeader(
                    pinned: true,
                    delegate: MekaarDetailStickyActionDelegate(
                      extent: MekaarDetailStickyActionBar.preferredExtentFor(
                        context,
                      ),
                      items: items,
                    ),
                  ),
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

  group('P2 — Tombol Aksi Detail Lengket di Bawah Header', () {
    final configs = <String, List<String>>{
      'Info Kontak': ['Obrolan', 'Panggilan', 'Video', 'Sembunyikan'],
      'Detail Guardian': ['Obrolan', 'Panggilan', 'Lacak GPS', 'Tukar Posisi'],
      'Info Grup': ['Cari', 'Bisukan', 'Tambah', 'Privasi'],
    };

    for (final entry in configs.entries) {
      testWidgets(
        '${entry.key}: baris aksi tetap lengket di bawah header saat scroll & dapat diketuk',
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
            buildDetailHarness(
              theme: MekaarTheme.lightTheme(),
              title: entry.key,
              items: items,
            ),
          );
          await tester.pumpAndSettle();

          // Memakai token frosted glass P1
          expect(find.byType(MekaarGlassBlurContainer), findsWidgets);
          expect(find.byType(BackdropFilter), findsWidgets);

          final topBarRect = tester.getRect(find.byType(MekaarTopBar));

          // Scroll jauh ke bawah sehingga header profil tergulung ke atas
          await tester.drag(
            find.byType(CustomScrollView),
            const Offset(0, -600),
          );
          await tester.pumpAndSettle();

          expect(find.text('Header Profil Ringkas'), findsNothing);

          // Baris aksi tetap lengket tepat di bawah MekaarTopBar & target >= 48dp
          final barRect = tester.getRect(
            find.byType(MekaarDetailStickyActionBar),
          );
          expect(barRect.top, greaterThanOrEqualTo(topBarRect.bottom - 1.0));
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

    testWidgets('bebas overflow pada TextScaler 2.0x (terang & gelap)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      for (final theme in [MekaarTheme.lightTheme(), MekaarTheme.darkTheme()]) {
        await tester.pumpWidget(
          buildDetailHarness(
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

    test('ketiga layar detail memakai bilah aksi lengket terpusat tanpa _buildActionHubItem', () {
      for (final path in [
        'lib/features/chat/screens/contact_settings_screen.dart',
        'lib/features/guardian/screens/guardian_detail_screen.dart',
        'lib/features/chat/screens/group_details_screen.dart',
      ]) {
        final src = File(path).readAsStringSync();
        expect(src, contains('MekaarDetailPullAvatarScaffold'));
        expect(src, isNot(contains('_buildActionHubItem')));
      }
      final scaffoldSrc = File(
        'lib/core/widgets/mekaar_detail_pull_avatar_header.dart',
      ).readAsStringSync();
      expect(scaffoldSrc, contains('MekaarDetailStickyActionDelegate'));
      expect(scaffoldSrc, contains('SliverPersistentHeader('));
    });
  });
}
