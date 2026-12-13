import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/icons.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/widgets/mekaar_detail_pull_avatar_header.dart';
import 'package:mekaar_chat/core/widgets/mekaar_detail_sticky_action_bar.dart';
import 'package:mekaar_chat/core/widgets/mekaar_scaffold.dart';
import 'package:solar_icons/solar_icons.dart';

void main() {
  group('P4 — Konsistensi Ikon Kembali Satu Glyph (MekaarIcons.back)', () {
    test('penjaga lib/: 0 kemunculan SolarIconsOutline/Bold.arrowLeft untuk kembali di luar icons.dart', () {
      final libDir = Directory('lib');
      final pattern = RegExp(r'\bSolarIcons(?:Outline|Bold)\.arrowLeft\b');
      final hits = <String>[];

      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final normalized = entity.path.replaceAll('\\', '/');
        if (normalized.endsWith('lib/core/constants/icons.dart')) continue;

        final lines = entity.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          if (pattern.hasMatch(lines[i])) {
            hits.add('$normalized:${i + 1}');
          }
        }
      }

      expect(hits, isEmpty);
    });

    testWidgets('header detail memakai token MekaarIcons.back di mode ringkas maupun tarik 1:1', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: MekaarScaffold(
              flat: true,
              body: MekaarDetailPullAvatarScaffold(
                title: 'Info Kontak',
                displayName: 'Budi Santoso',
                avatarInitial: 'B',
                actionItems: const [
                  MekaarDetailActionItem(
                    icon: SolarIconsOutline.chatRoundDots,
                    label: 'Obrolan',
                    onTap: _noop,
                  ),
                ],
                bodySlivers: const [
                  SliverToBoxAdapter(child: SizedBox(height: 120)),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      var backIcon = tester.widget<Icon>(
        find.descendant(
          of: find.byTooltip('Kembali'),
          matching: find.byType(Icon),
        ),
      );
      expect(backIcon.icon, MekaarIcons.back);

      await tester.drag(find.byType(CustomScrollView), const Offset(0, 140));
      await tester.pumpAndSettle();

      backIcon = tester.widget<Icon>(
        find.descendant(
          of: find.byTooltip('Kembali'),
          matching: find.byType(Icon),
        ),
      );
      expect(backIcon.icon, MekaarIcons.back);
    });
  });
}

void _noop() {}
