import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/public_urls.dart';
import 'package:mekaar_chat/core/utils/public_url_launcher.dart';
import 'package:mekaar_chat/data/services/update_service.dart';
import 'package:mekaar_chat/features/settings/screens/about_mekaar_screen.dart';

class _FakeUpdateService implements UpdateService {
  @override
  Future<String> getCurrentVersion() async => '3.0.0';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final launchedUrls = <Uri>[];

  setUp(() {
    launchedUrls.clear();
    MekaarPublicUrlLauncher.testLaunchOverride = (uri) async {
      launchedUrls.add(uri);
      return true;
    };
  });

  tearDown(() {
    MekaarPublicUrlLauncher.testLaunchOverride = null;
  });

  Widget buildTestWidget() {
    return ProviderScope(
      overrides: [
        updateServiceProvider.overrideWithValue(_FakeUpdateService()),
      ],
      child: const MaterialApp(
        home: AboutMekaarScreen(),
      ),
    );
  }

  group('AboutMekaarScreen Tests', () {
    testWidgets(
      'Merender layar Tentang Mekaar dengan 5 tautan situs publik resmi',
      (tester) async {
        await tester.pumpWidget(buildTestWidget());
        await tester.pumpAndSettle();

        expect(find.text('Mekaar'), findsOneWidget);
        expect(find.text('Privasimu, pilihanmu'), findsOneWidget);
        expect(find.text('v3.0.0'), findsOneWidget);

        expect(find.text('Arsitektur & Keamanan'), findsOneWidget);
        expect(find.text('Kebijakan Privasi'), findsOneWidget);
        expect(find.text('Syarat Layanan'), findsOneWidget);
        expect(find.text('Perizinan Perangkat'), findsOneWidget);
        expect(find.text('Pusat Legal & Hapus Akun'), findsOneWidget);
      },
    );

    testWidgets(
      'Mengetuk tombol Quick Hub dan 5 menu membuka URL MekaarPublicUrls yang tepat',
      (tester) async {
        await tester.pumpWidget(buildTestWidget());
        await tester.pumpAndSettle();

        await tester.tap(find.text('Bantuan'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('GitHub'));
        await tester.pumpAndSettle();

        final tiles = <(String, Uri)>[
          ('Arsitektur & Keamanan', MekaarPublicUrls.architecture()),
          ('Kebijakan Privasi', MekaarPublicUrls.privacy()),
          ('Syarat Layanan', MekaarPublicUrls.terms()),
          ('Perizinan Perangkat', MekaarPublicUrls.permissions()),
          ('Pusat Legal & Hapus Akun', MekaarPublicUrls.legal()),
        ];

        for (final entry in tiles) {
          final target = find.text(entry.$1);
          await tester.ensureVisible(target);
          await tester.tap(target);
          await tester.pumpAndSettle();
        }

        expect(
          launchedUrls,
          equals([
            MekaarPublicUrls.support(),
            Uri.parse('https://github.com/tholeteplok/Mekaar-chat'),
            MekaarPublicUrls.architecture(),
            MekaarPublicUrls.privacy(),
            MekaarPublicUrls.terms(),
            MekaarPublicUrls.permissions(),
            MekaarPublicUrls.legal(),
          ]),
        );
      },
    );

    testWidgets('tagline_baru_tiga_permukaan', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: ThemeData.dark(),
            home: const AboutMekaarScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Privasimu, pilihanmu'), findsOneWidget);
      expect(find.textContaining('Bicara'), findsNothing);
    });
  });
}
