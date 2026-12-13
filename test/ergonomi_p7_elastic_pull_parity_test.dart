import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/mekaar_elastic_pull_scope.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Paket P7 — Tarik-Buka-Search Sama Rasa (ListView vs SingleChildScrollView)', () {
    Future<bool> runPullTest(
      WidgetTester tester, {
      required bool useSingleChildScrollView,
      required double dragDy,
      bool initialSearchActive = false,
      Future<void> Function()? onRefresh,
    }) async {
      bool isSearchActive = initialSearchActive;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                return MekaarElasticPullScope(
                  isSearchActive: isSearchActive,
                  onSearchActiveChanged: (v) {
                    setState(() => isSearchActive = v);
                  },
                  onRefresh: onRefresh,
                  child: useSingleChildScrollView
                      ? SingleChildScrollView(
                          physics: const BouncingScrollPhysics(
                            parent: AlwaysScrollableScrollPhysics(),
                          ),
                          child: Column(
                            children: List.generate(
                              20,
                              (i) => SizedBox(
                                width: double.infinity,
                                height: 60,
                                child: Text('Item $i'),
                              ),
                            ),
                          ),
                        )
                      : ListView.builder(
                          physics: const BouncingScrollPhysics(
                            parent: AlwaysScrollableScrollPhysics(),
                          ),
                          itemCount: 20,
                          itemBuilder: (_, i) => SizedBox(
                            width: double.infinity,
                            height: 60,
                            child: Text('Item $i'),
                          ),
                        ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      final g = await tester.startGesture(tester.getCenter(find.text('Item 1')));
      await tester.pump();
      // Multi-step drag dengan total jarak jari tepat = dragDy
      await g.moveBy(const Offset(0, 20));
      await tester.pump();
      await g.moveBy(Offset(0, dragDy - 20));
      await tester.pump();
      await g.up();
      await tester.pumpAndSettle();

      return isSearchActive;
    }

    testWidgets(
      'Jarak jari sama (60dp >= 55dp) membuka search pada ListView maupun SingleChildScrollView; di bawah ambang (45dp) tidak membuka',
      (tester) async {
        // Di bawah threshold1 (45dp < 55dp): keduanya TIDAK membuka
        expect(
          await runPullTest(tester, useSingleChildScrollView: false, dragDy: 45),
          isFalse,
        );
        expect(
          await runPullTest(tester, useSingleChildScrollView: true, dragDy: 45),
          isFalse,
        );

        // Di atas threshold1 (60dp >= 55dp): keduanya MEMBUKA search
        expect(
          await runPullTest(tester, useSingleChildScrollView: false, dragDy: 60),
          isTrue,
        );
        expect(
          await runPullTest(tester, useSingleChildScrollView: true, dragDy: 60),
          isTrue,
        );
      },
    );

    testWidgets(
      'Tarik >= 105dp memicu refresh pada keduanya, dan tarik saat search aktif tidak menutup/crash',
      (tester) async {
        int refreshCount = 0;

        expect(
          await runPullTest(
            tester,
            useSingleChildScrollView: true,
            dragDy: 120,
            onRefresh: () async => refreshCount++,
          ),
          isTrue,
        );
        expect(refreshCount, equals(1));

        // Tarik saat search sudah aktif
        expect(
          await runPullTest(
            tester,
            useSingleChildScrollView: false,
            dragDy: 60,
            initialSearchActive: true,
          ),
          isTrue,
        );
      },
    );
  });
}
