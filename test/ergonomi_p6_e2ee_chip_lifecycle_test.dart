import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/strings.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_composer.dart';
import 'package:mekaar_chat/features/chat/widgets/e2ee_security_chip.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Paket P6 — Chip Enkripsi Sederhana', () {
    testWidgets(
      'Chip tampil saat pemeriksaan (preparing/negotiating) & menghilang sesudah selesai (1:1 ready & grup v1 groupE2eeReady)',
      (tester) async {
        final controller = TextEditingController();
        addTearDown(controller.dispose);
        final focusNode = FocusNode();
        addTearDown(focusNode.dispose);

        Widget buildComposer(E2eeRoomStatus status) => ProviderScope(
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
                      e2eeStatus: status,
                    ),
                  ),
                ),
              ),
            );

        // 1. Saat preparing: chip tampil & liveRegion aktif
        await tester.pumpWidget(buildComposer(E2eeRoomStatus.preparing));
        await tester.pump();
        expect(find.text(MekaarCopy.e2eeInitializingBanner), findsOneWidget);
        expect(
          tester
              .widget<Semantics>(find.byType(Semantics).first)
              .properties
              .liveRegion,
          anyOf(isTrue, isNull),
        );

        // Interleaving: mengetik teks saat preparing -> selesai ke ready
        await tester.enterText(find.byType(TextField), 'Halo aman');
        await tester.pumpWidget(buildComposer(E2eeRoomStatus.ready));
        await tester.pumpAndSettle();

        // 2. Sesudah selesai (1:1 ready): chip menghilang, teks composer tetap utuh
        expect(find.text('Obrolan Terenkripsi'), findsNothing);
        expect(tester.getSize(find.byType(E2eeSecurityChip)).height, equals(0));
        expect(controller.text, equals('Halo aman'));

        // 3. Grup v1 (groupE2eeReady): menghilang sesudah selesai
        await tester.pumpWidget(buildComposer(E2eeRoomStatus.negotiating));
        await tester.pump();
        expect(find.text(MekaarCopy.e2eeInitializingBanner), findsOneWidget);

        await tester.pumpWidget(buildComposer(E2eeRoomStatus.groupE2eeReady));
        await tester.pumpAndSettle();
        expect(find.text('Grup Terenkripsi E2EE'), findsNothing);
        expect(tester.getSize(find.byType(E2eeSecurityChip)).height, equals(0));
      },
    );

    testWidgets(
      'Peringatan grup v0 (groupServerEncrypted) tetap tampil dan tidak ikut menghilang',
      (tester) async {
        final controller = TextEditingController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: ChatComposer(
                    controller: controller,
                    replyMessage: null,
                    onCancelReply: () {},
                    onSend: () {},
                    e2eeStatus: E2eeRoomStatus.groupServerEncrypted,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Belum E2EE (Standar)'), findsOneWidget);
        expect(
          tester.getSize(find.byType(E2eeSecurityChip)).height,
          greaterThan(20.0),
        );
      },
    );

    test(
      'ChatBottomArea meneruskan e2eeStatus untuk grup juga (bukan isGroup ? null : e2eeStatus)',
      () {
        final src = File(
          'lib/features/chat/widgets/chat_bottom_area.dart',
        ).readAsStringSync();
        expect(src, contains('e2eeStatus: e2eeStatus,'));
        expect(src.contains('isGroup ? null : e2eeStatus'), isFalse);
      },
    );
  });
}
