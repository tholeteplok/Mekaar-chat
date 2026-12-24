import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/dimensions.dart';
import 'package:mekaar_chat/core/widgets/mekaar_bottom_sheet.dart';
import 'package:solar_icons/solar_icons.dart';

void main() {
  Widget wrapSheet({
    required Widget sheet,
    ThemeMode themeMode = ThemeMode.light,
    EdgeInsets viewInsets = EdgeInsets.zero,
  }) {
    return MaterialApp(
      theme: ThemeData.light(useMaterial3: true),
      darkTheme: ThemeData.dark(useMaterial3: true),
      themeMode: themeMode,
      home: MediaQuery(
        data: MediaQueryData(
          size: const Size(400, 800),
          viewInsets: viewInsets,
        ),
        child: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: sheet,
          ),
        ),
      ),
    );
  }

  group('MekaarBottomSheet header alignment & tokens', () {
    testWidgets('start variant renders title, subtitle, icon chip, badge, and close button on one row', (tester) async {
      await tester.pumpWidget(
        wrapSheet(
          sheet: const MekaarBottomSheet(
            title: 'Pembersihan Terjadwal',
            subtitle: 'Hapus seluruh pesan untuk kedua pihak',
            icon: SolarIconsBold.clockCircle,
            badge: Text('Kedua Pihak'),
            headerAlignment: MekaarSheetHeaderAlignment.start,
            child: Text('Konten'),
          ),
        ),
      );

      expect(find.byKey(MekaarBottomSheet.headerKey), findsOneWidget);
      expect(find.byKey(MekaarBottomSheet.headerIconChipKey), findsOneWidget);
      expect(find.byKey(MekaarBottomSheet.headerDividerKey), findsOneWidget);
      expect(find.text('Kedua Pihak'), findsOneWidget);
      expect(find.byTooltip('Tutup'), findsOneWidget);

      final closeSize = tester.getSize(find.byKey(MekaarBottomSheet.closeButtonKey));
      expect(closeSize.width, greaterThanOrEqualTo(MekaarSizes.touchTargetMin));
      expect(closeSize.height, greaterThanOrEqualTo(MekaarSizes.touchTargetMin));

      final headerRect = tester.getRect(find.byKey(MekaarBottomSheet.headerKey));
      final titleRect = tester.getRect(find.text('Pembersihan Terjadwal'));
      final closeRect = tester.getRect(find.byKey(MekaarBottomSheet.closeButtonKey));
      expect(titleRect.top, greaterThanOrEqualTo(headerRect.top));
      expect(closeRect.center.dy, closeTo(headerRect.center.dy, 2.0));

      final handle = tester.ensureSemantics();
      expect(
        find.bySemanticsLabel(RegExp('Pembersihan Terjadwal')),
        findsOneWidget,
      );
      final titleSemantics = tester.widget<Semantics>(
        find.ancestor(
          of: find.text('Pembersihan Terjadwal'),
          matching: find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.header == true,
          ),
        ),
      );
      expect(titleSemantics.properties.header, isTrue);
      handle.dispose();
    });

    testWidgets('default (center) variant keeps title centered and close button aligned on same row', (tester) async {
      await tester.pumpWidget(
        wrapSheet(
          sheet: const MekaarBottomSheet(
            title: 'Undangan Chat',
            subtitle: 'Tentukan siapa yang dapat mengirim pesan langsung.',
            child: Text('Opsi'),
          ),
        ),
      );

      expect(find.byKey(MekaarBottomSheet.headerDividerKey), findsOneWidget);
      final sheetRect = tester.getRect(find.byType(MekaarBottomSheet));
      final titleRect = tester.getRect(find.text('Undangan Chat'));
      final closeRect = tester.getRect(find.byKey(MekaarBottomSheet.closeButtonKey));

      expect(titleRect.center.dx, closeTo(sheetRect.center.dx, 2.0));
      expect(closeRect.right, lessThanOrEqualTo(sheetRect.right));
      expect(titleRect.top, lessThan(closeRect.bottom));
      expect(titleRect.bottom, greaterThan(closeRect.top));
    });

    testWidgets('untitled action sheet shows close button only without divider', (tester) async {
      await tester.pumpWidget(
        wrapSheet(
          sheet: const MekaarBottomSheet(
            child: Text('Menu aksi'),
          ),
        ),
      );

      expect(find.byKey(MekaarBottomSheet.closeButtonKey), findsOneWidget);
      expect(find.byKey(MekaarBottomSheet.headerDividerKey), findsNothing);
    });

    testWidgets('leading avatar variant renders cleanly in start mode', (tester) async {
      await tester.pumpWidget(
        wrapSheet(
          sheet: const MekaarBottomSheet(
            title: 'Mika',
            subtitle: 'Online',
            leading: CircleAvatar(key: Key('test_avatar'), child: Text('M')),
            headerAlignment: MekaarSheetHeaderAlignment.start,
            child: Text('Aksi'),
          ),
        ),
      );

      expect(find.byKey(const Key('test_avatar')), findsOneWidget);
      expect(find.byKey(MekaarBottomSheet.headerIconChipKey), findsNothing);
      expect(find.byKey(MekaarBottomSheet.headerDividerKey), findsOneWidget);
    });

    testWidgets('respects keyboard viewInsets and theme switch without changing header layout', (tester) async {
      await tester.pumpWidget(
        wrapSheet(
          themeMode: ThemeMode.light,
          viewInsets: const EdgeInsets.only(bottom: 280),
          sheet: const MekaarBottomSheet(
            title: 'Tema & Keyboard',
            subtitle: 'Uji konsistensi header',
            child: Text('Input'),
          ),
        ),
      );

      final lightHeaderSize = tester.getSize(find.byKey(MekaarBottomSheet.headerKey));

      await tester.pumpWidget(
        wrapSheet(
          themeMode: ThemeMode.dark,
          viewInsets: const EdgeInsets.only(bottom: 280),
          sheet: const MekaarBottomSheet(
            title: 'Tema & Keyboard',
            subtitle: 'Uji konsistensi header',
            child: Text('Input'),
          ),
        ),
      );

      final darkHeaderSize = tester.getSize(find.byKey(MekaarBottomSheet.headerKey));
      expect(darkHeaderSize, equals(lightHeaderSize));
    });
  });
}
