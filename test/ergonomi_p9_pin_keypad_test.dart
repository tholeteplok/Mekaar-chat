import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/widgets/animations.dart';
import 'package:mekaar_chat/core/widgets/mekaar_pin_keypad.dart';

void main() {
  Widget buildHarness({
    required ThemeData theme,
    required ValueChanged<String> onKeyTap,
    double textScale = 1.0,
    String? bottomLeftLabel,
    VoidCallback? onBottomLeftTap,
  }) {
    return MaterialApp(
      theme: theme,
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: Scaffold(
            body: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: MekaarPinKeypad(
                  onKeyTap: onKeyTap,
                  bottomLeftLabel: bottomLeftLabel,
                  onBottomLeftTap: onBottomLeftTap,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  group('Ergonomi P9 - MekaarPinKeypad terpusat', () {
    for (final entry in {
      'terang': MekaarTheme.lightTheme(),
      'gelap': MekaarTheme.darkTheme(),
    }.entries) {
      testWidgets(
        'geometri lebar penuh, target >=56dp, celah rapat, dan ukuran backspace identik (${entry.key})',
        (tester) async {
          tester.view.physicalSize = const Size(360, 800);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final tapped = <String>[];
          await tester.pumpWidget(
            buildHarness(theme: entry.value, onKeyTap: tapped.add),
          );
          await tester.pumpAndSettle();

          // Tidak memakai InkWell / InkResponse di dalam keypad.
          expect(
            find.descendant(
              of: find.byType(MekaarPinKeypad),
              matching: find.byType(InkWell),
            ),
            findsNothing,
          );
          expect(
            find.descendant(
              of: find.byType(MekaarPinKeypad),
              matching: find.byType(InkResponse),
            ),
            findsNothing,
          );

          // Menggunakan PressableScale(scale: 0.92).
          final scales = tester
              .widgetList<PressableScale>(
                find.descendant(
                  of: find.byType(MekaarPinKeypad),
                  matching: find.byType(PressableScale),
                ),
              )
              .toList();
          expect(scales.length, 11); // 0..9 + backspace
          for (final s in scales) {
            expect(s.scale, 0.92);
          }

          // Cek ukuran tombol digit 0..9 dan backspace >= 56dp dan identik.
          final digit1Rect = tester.getRect(find.bySemanticsLabel('Angka 1'));
          final digit2Rect = tester.getRect(find.bySemanticsLabel('Angka 2'));
          final digit3Rect = tester.getRect(find.bySemanticsLabel('Angka 3'));
          final backspaceRect = tester.getRect(
            find.bySemanticsLabel('Hapus digit terakhir'),
          );

          for (var d = 0; d <= 9; d++) {
            final rect = tester.getRect(find.bySemanticsLabel('Angka $d'));
            expect(rect.width, greaterThanOrEqualTo(56.0));
            expect(rect.height, greaterThanOrEqualTo(56.0));
            expect(rect.width, closeTo(digit1Rect.width, 0.01));
            expect(rect.height, closeTo(digit1Rect.height, 0.01));
          }

          expect(backspaceRect.width, greaterThanOrEqualTo(56.0));
          expect(backspaceRect.height, greaterThanOrEqualTo(56.0));
          expect(backspaceRect.width, closeTo(digit1Rect.width, 0.01));
          expect(backspaceRect.height, closeTo(digit1Rect.height, 0.01));

          // Celah antar kolom rapat (<= 16dp) dan memanfaatkan lebar wadah penuh.
          final gap12 = digit2Rect.left - digit1Rect.right;
          final gap23 = digit3Rect.left - digit2Rect.right;
          expect(gap12, greaterThan(0.0));
          expect(gap12, lessThanOrEqualTo(16.0));
          expect(gap23, closeTo(gap12, 0.5));
          expect(digit3Rect.right - digit1Rect.left, closeTo(312.0, 1.0));
        },
      );
    }

    testWidgets('urutan Semantics TalkBack dan aktivasi tap berfungsi', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final semanticsHandle = tester.ensureSemantics();
      try {
        final tapped = <String>[];
        var leftTapped = false;
        await tester.pumpWidget(
          buildHarness(
            theme: MekaarTheme.lightTheme(),
            onKeyTap: tapped.add,
            bottomLeftLabel: 'Lupa\nPIN?',
            onBottomLeftTap: () => leftTapped = true,
          ),
        );
        await tester.pumpAndSettle();

        final expectedLabels = [
          for (var i = 1; i <= 9; i++) 'Angka $i',
          'Lupa PIN?',
          'Angka 0',
          'Hapus digit terakhir',
        ];

        for (final label in expectedLabels) {
          final finder = find.bySemanticsLabel(label);
          expect(finder, findsOneWidget);
          final data = tester.getSemantics(finder).getSemanticsData();
          expect(data.flagsCollection.isButton, isTrue);
          expect(data.hasAction(SemanticsAction.tap), isTrue);
        }

        tester.semantics.performAction(
          find.semantics.byLabel('Angka 5'),
          SemanticsAction.tap,
        );
        tester.semantics.performAction(
          find.semantics.byLabel('Hapus digit terakhir'),
          SemanticsAction.tap,
        );
        tester.semantics.performAction(
          find.semantics.byLabel('Lupa PIN?'),
          SemanticsAction.tap,
        );
        await tester.pump();

        expect(tapped, ['5', '⌫']);
        expect(leftTapped, isTrue);
      } finally {
        semanticsHandle.dispose();
      }
    });

    testWidgets('bebas overflow pada TextScaler 2.0x (terang & gelap)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      for (final theme in [MekaarTheme.lightTheme(), MekaarTheme.darkTheme()]) {
        await tester.pumpWidget(
          buildHarness(
            theme: theme,
            onKeyTap: (_) {},
            textScale: 2.0,
            bottomLeftLabel: 'Lupa\nPIN?',
            onBottomLeftTap: () {},
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
    });
  });
}
