import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/widgets/mekaar_banner.dart';
import 'package:mekaar_chat/core/widgets/mekaar_dialog.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_composer.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_location_picker_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Paket P4 — ERG-09/10/11 Target Bersarang', () {
    testWidgets(
      'T-P4-1: Chip mic<->kamera >=48x48dp, celah >=8dp dari tombol utama, & meleset 4dp tidak memulai rekam/kamera',
      (tester) async {
        final controller = TextEditingController();
        addTearDown(controller.dispose);
        final focusNode = FocusNode();
        addTearDown(focusNode.dispose);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: ChatComposer(
                    controller: controller,
                    focusNode: focusNode,
                    replyMessage: null,
                    onCancelReply: () {},
                    onSend: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final toggleFinder = find.bySemanticsLabel('Beralih ke kamera');
        final mainBtnFinder = find.bySemanticsLabel('Rekam suara');
        expect(toggleFinder, findsOneWidget);
        expect(mainBtnFinder, findsOneWidget);

        final toggleRect = tester.getRect(toggleFinder);
        final mainRect = tester.getRect(mainBtnFinder);

        expect(toggleRect.width, greaterThanOrEqualTo(48.0));
        expect(toggleRect.height, greaterThanOrEqualTo(48.0));
        expect(mainRect.top - toggleRect.bottom, greaterThanOrEqualTo(8.0));

        // Ketuk tepat di pusat chip -> beralih ke mode kamera (bukan mulai rekam)
        await tester.tapAt(toggleRect.center);
        await tester.pump();
        expect(find.bySemanticsLabel('Beralih ke mikrofon'), findsOneWidget);
        expect(find.bySemanticsLabel('Buka kamera'), findsOneWidget);

        // Ketuk meleset 4dp ke bawah dari pusat chip -> tetap beralih mode, bukan buka kamera
        final toggleRect2 = tester.getRect(
          find.bySemanticsLabel('Beralih ke mikrofon'),
        );
        await tester.tapAt(toggleRect2.center + const Offset(0, 4));
        await tester.pump();
        expect(find.bySemanticsLabel('Beralih ke kamera'), findsOneWidget);
        expect(find.bySemanticsLabel('Rekam suara'), findsOneWidget);

        // Ketuk meleset 4dp di tepi bawah chip -> tidak pernah memicu rekam/kamera
        final toggleRect3 = tester.getRect(
          find.bySemanticsLabel('Beralih ke kamera'),
        );
        await tester.tapAt(Offset(toggleRect3.center.dx, toggleRect3.bottom - 2));
        await tester.pump();
        expect(find.bySemanticsLabel('Beralih ke mikrofon'), findsOneWidget);
      },
    );

    test(
      'T-P4-2: chat_screen.dart menutup banner kunci 1:1 & grup lewat MekaarDialog.showConfirmation verbatim + tombol x >=48x48dp',
      () {
        final src = File(
          'lib/features/chat/screens/chat_screen.dart',
        ).readAsStringSync();

        expect(src, contains("title: 'Tutup peringatan kunci?'"));
        expect(
          src,
          contains(
            'Perubahan kunci kontak ini akan ditandai sudah diperiksa, tanpa verifikasi sidik jari.',
          ),
        );
        expect(src, contains("child: const Text('Batal')"));
        expect(src, contains("child: const Text('Tandai Sudah Diperiksa')"));
        expect(src, contains('onConfirmed: _dismissKeyChangedBanner'));
        expect(src, contains('onConfirmed: _dismissGroupKeyChangedBanner'));
        expect(src, contains('minWidth: 48'));
        expect(src, contains('minHeight: 48'));
      },
    );

    testWidgets(
      'T-P4-2: Dialog konfirmasi verbatim hanya memanggil acknowledge setelah tombol kedua ditekan',
      (tester) async {
        int acknowledged = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => MekaarBanner(
                  key: const ValueKey('e2ee_key_changed_banner'),
                  color: MekaarColors.warnAmber,
                  content: const Text('Kunci keamanan berubah'),
                  action: IconButton(
                    tooltip: 'Tutup peringatan',
                    padding: const EdgeInsets.all(12),
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    icon: const Icon(Icons.close),
                    onPressed: () async {
                      final confirmed =
                          await MekaarDialog.showConfirmation<bool>(
                        context: context,
                        title: 'Tutup peringatan kunci?',
                        message:
                            'Perubahan kunci kontak ini akan ditandai sudah diperiksa, tanpa verifikasi sidik jari.',
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.of(context).pop(false),
                            child: const Text('Batal'),
                          ),
                          ElevatedButton(
                            onPressed: () => Navigator.of(context).pop(true),
                            child: const Text('Tandai Sudah Diperiksa'),
                          ),
                        ],
                      );
                      if (confirmed == true) {
                        acknowledged++;
                      }
                    },
                  ),
                ),
              ),
            ),
          ),
        );

        final closeFinder = find.byTooltip('Tutup peringatan');
        final closeSize = tester.getSize(closeFinder);
        expect(closeSize.width, greaterThanOrEqualTo(48.0));
        expect(closeSize.height, greaterThanOrEqualTo(48.0));

        // Ketuk X -> muncul dialog verbatim, Batal tidak acknowledge
        await tester.tap(closeFinder);
        await tester.pumpAndSettle();
        expect(find.text('Tutup peringatan kunci?'), findsOneWidget);
        expect(
          find.text(
            'Perubahan kunci kontak ini akan ditandai sudah diperiksa, tanpa verifikasi sidik jari.',
          ),
          findsOneWidget,
        );
        await tester.tap(find.text('Batal'));
        await tester.pumpAndSettle();
        expect(acknowledged, equals(0));

        // Ketuk X lagi -> tekan Tandai Sudah Diperiksa -> acknowledge = 1
        await tester.tap(closeFinder);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Tandai Sudah Diperiksa'));
        await tester.pumpAndSettle();
        expect(acknowledged, equals(1));
      },
    );

    testWidgets(
      'T-P4-3: Tombol "Lihat Nama Area" >=48dp tinggi & ketuk/meleset 4dp tidak pernah mengirim lokasi',
      (tester) async {
        int sentLocations = 0;

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: ChatLocationPickerSheet(
                    chatId: 'room-p4',
                    onSendLocation: ({double? latitude, double? longitude}) async {
                      sentLocations++;
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final areaBtnFinder = find.ancestor(
          of: find.text('Lihat Nama Area'),
          matching: find.byType(TextButton),
        );
        expect(areaBtnFinder, findsOneWidget);

        final areaRect = tester.getRect(areaBtnFinder);
        expect(areaRect.height, greaterThanOrEqualTo(48.0));

        // Ketuk tepat di tengah & meleset 4dp ke atas di sekitar tepi tombol -> tidak kirim lokasi
        await tester.tapAt(areaRect.center);
        await tester.pump();
        await tester.tapAt(Offset(areaRect.center.dx, areaRect.top + 4));
        await tester.pump();
        expect(sentLocations, equals(0));

        // Ketuk baris 'Kirim Lokasi Ini' -> kirim lokasi
        await tester.tap(find.text('Kirim Lokasi Ini'));
        await tester.pump();
        expect(sentLocations, equals(1));
      },
    );
  });
}
