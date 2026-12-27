import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/public_urls.dart';
import 'package:mekaar_chat/core/constants/strings.dart';
import 'package:mekaar_chat/core/utils/bug_report_builder.dart';
import 'package:mekaar_chat/core/utils/public_url_launcher.dart';
import 'package:mekaar_chat/core/widgets/mekaar_bug_report_sheet.dart';
import 'package:mekaar_chat/data/services/update_service.dart';
import 'package:mekaar_chat/features/settings/screens/about_mekaar_screen.dart';
import 'package:mekaar_chat/features/settings/screens/diagnostics_settings_screen.dart';

class _FakeUpdateService implements UpdateService {
  @override
  Future<String> getCurrentVersion() async => '3.0.0';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final launchedUrls = <Uri>[];
  final copiedTexts = <String>[];

  setUp(() {
    launchedUrls.clear();
    copiedTexts.clear();
    MekaarPublicUrlLauncher.testLaunchOverride = (uri) async {
      launchedUrls.add(uri);
      return true;
    };
  });

  tearDown(() {
    MekaarPublicUrlLauncher.testLaunchOverride = null;
  });

  group('BugReportBuilder unit & matriks', () {
    test('matriks versi x bucket perangkat memformat bersih dan menolak merek mentah', () {
      // Versi ada + bucket dikenal
      final known = BugReportBuilder.build(
        appVersion: '3.0.0',
        platform: 'android',
        osBucket: '14_plus',
        ramBucket: '6_8gb',
      );
      expect(known.body, contains('- Versi aplikasi: v3.0.0'));
      expect(known.body, contains('- Platform: Android'));
      expect(known.body, contains('- Kelas perangkat: OS Android 14+, RAM 6-8 GB'));

      // Versi kosong / 0.0.0 + bucket tidak dikenal / merek mentah
      for (final emptyVer in [null, '', '   ', '0.0.0']) {
        final unknown = BugReportBuilder.build(
          appVersion: emptyVer,
          platform: 'Pixel 9 Pro',
          osBucket: 'Android 15 Build XYZ',
          ramBucket: '12345678900',
        );
        expect(unknown.body, contains('- Versi aplikasi: Tidak diketahui'));
        expect(unknown.body, contains('- Platform: Lainnya'));
        expect(
          unknown.body,
          contains('- Kelas perangkat: OS Tidak diketahui, RAM Tidak diketahui'),
        );
        expect(unknown.body, isNot(contains('Pixel')));
        expect(unknown.body, isNot(contains('12345678900')));
      }
    });

    test('ketiga saluran memakai isi laporan identik dan karakter khusus ter-encode', () {
      final channels = BugReportBuilder.buildChannels(
        appVersion: 'v3.0.0',
        platform: 'ios',
        osBucket: 'ios_17_plus',
        ramBucket: 'gte_12gb',
        titleOverride: '[Bug]: karakter & # ? "khusus"',
      );

      final gh = channels.githubIssueUri;
      final mail = channels.supportEmailUri;

      expect(gh.host, 'github.com');
      expect(gh.path, '/tholeteplok/Mekaar-chat/issues/new');
      expect(gh.queryParameters['template'], 'laporan_bug.md');
      expect(gh.queryParameters['title'], '[Bug]: karakter & # ? "khusus"');
      expect(gh.queryParameters['body'], equals(channels.clipboardText));

      expect(mail.scheme, 'mailto');
      expect(mail.path, MekaarPublicUrls.supportEmail);
      expect(mail.queryParameters['subject'], '[Bug]: karakter & # ? "khusus"');
      expect(mail.queryParameters['body'], equals(channels.clipboardText));

      // Pastikan query string mentah tidak pecah oleh &, #, ? atau newline
      expect(gh.query, isNot(contains('\n')));
      expect(gh.query, contains('%0A'));
      expect(gh.query, contains('%26'));
      expect(gh.query, contains('%23'));
    });

    test('prefill_laporan_bug_tanpa_identitas_dan_mode_sesi', () {
      final content = BugReportBuilder.build(
        appVersion: '3.0.0',
        platform: 'android',
        osBucket: '12_13',
        ramBucket: 'lte_4gb',
      );
      final lower = content.body.toLowerCase();
      for (final forbidden in [
        'username',
        'user id',
        'user_id',
        'supabase.co',
        'server',
        'kontak',
        'isi pesan',
        'mode sesi',
        'master',
        'guest',
        'decoy',
        'duress',
      ]) {
        expect(lower.contains(forbidden), isFalse, reason: 'Dilarang memuat: $forbidden');
      }
    });
  });

  group('MekaarBugReportSheet widget & interleaving', () {
    testWidgets('sheet_laporkan_bug_identik_antar_sesi', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => MekaarBugReportSheet.show(
                  ctx,
                  environmentLoader: () async => const BugReportEnvironment(
                    appVersion: '3.0.0',
                    platform: 'android',
                    osBucket: '14_plus',
                    ramBucket: '6_8gb',
                  ),
                  clipboardWriter: (t) async => copiedTexts.add(t),
                ),
                child: const Text('Buka'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Buka'));
      await tester.pumpAndSettle();

      expect(find.text(MekaarCopy.bugReportSheetTitle), findsOneWidget);
      expect(find.text(MekaarCopy.bugReportScopeNotice), findsOneWidget);
      expect(find.text(MekaarCopy.bugReportGithubTitle), findsOneWidget);
      expect(find.text(MekaarCopy.bugReportGithubSubtitle), findsOneWidget);
      expect(find.text(MekaarCopy.bugReportEmailTitle), findsOneWidget);
      expect(find.text(MekaarCopy.bugReportEmailSubtitle), findsOneWidget);
      expect(find.text(MekaarCopy.bugReportCopyTitle), findsOneWidget);
      expect(find.text(MekaarCopy.bugReportCopySubtitle), findsOneWidget);
      expect(find.text(MekaarCopy.bugReportPrivacyWarning), findsOneWidget);
      expect(find.textContaining('Mode Sesi'), findsNothing);
      expect(find.textContaining('Master'), findsNothing);
      expect(find.textContaining('Guest'), findsNothing);
    });

    testWidgets('ketuk ganda pilihan saluran tidak meluncurkan dua kali', (tester) async {
      final completer = Completer<bool>();
      var calls = 0;
      MekaarPublicUrlLauncher.testLaunchOverride = (uri) {
        calls++;
        launchedUrls.add(uri);
        return completer.future;
      };

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => MekaarBugReportSheet.show(
                  ctx,
                  environmentLoader: () async => const BugReportEnvironment(
                    appVersion: '3.0.0',
                    platform: 'android',
                    osBucket: '14_plus',
                    ramBucket: '6_8gb',
                  ),
                ),
                child: const Text('Buka'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Buka'));
      await tester.pumpAndSettle();

      final githubTile = find.byKey(const ValueKey('bug_report_channel_github'));
      await tester.tap(githubTile);
      await tester.pump();
      await tester.tap(githubTile, warnIfMissed: false);
      await tester.pump();

      expect(calls, 1);
      completer.complete(true);
      await tester.pumpAndSettle();
      expect(calls, 1);
    });

    testWidgets('peluncuran URL gagal menampilkan pesan jujur dan salin teks tetap bekerja',
        (tester) async {
      MekaarPublicUrlLauncher.testLaunchOverride = (_) async => false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => MekaarBugReportSheet.show(
                  ctx,
                  environmentLoader: () async => const BugReportEnvironment(
                    appVersion: '3.0.0',
                    platform: 'android',
                    osBucket: '14_plus',
                    ramBucket: '6_8gb',
                  ),
                  clipboardWriter: (t) async => copiedTexts.add(t),
                ),
                child: const Text('Buka'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Buka'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('bug_report_channel_email')));
      await tester.pumpAndSettle();

      expect(find.text(MekaarCopy.bugReportLaunchFailedNotice), findsOneWidget);
      final fallbackCopy = find.byKey(const ValueKey('bug_report_fallback_copy_btn'));
      expect(fallbackCopy, findsOneWidget);

      await tester.tap(fallbackCopy);
      await tester.pumpAndSettle();

      expect(copiedTexts.length, 1);
      expect(copiedTexts.single, contains('- Versi aplikasi: v3.0.0'));
      expect(find.text(MekaarCopy.bugReportCopiedSuccess), findsOneWidget);
    });

    testWidgets('buka sheet dari Tentang Mekaar dan Log Diagnostik bergantian', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            updateServiceProvider.overrideWithValue(_FakeUpdateService()),
          ],
          child: const MaterialApp(home: AboutMekaarScreen()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('about_report_bug_action')));
      await tester.pumpAndSettle();
      expect(find.byType(MekaarBugReportSheet), findsOneWidget);
      // Tutup sheet di tengah pilihan
      Navigator.of(tester.element(find.byType(MekaarBugReportSheet))).pop();
      await tester.pumpAndSettle();
      expect(find.byType(MekaarBugReportSheet), findsNothing);

      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('diag_scope'),
          child: const MaterialApp(home: DiagnosticsSettingsScreen()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.ensureVisible(
        find.byKey(const ValueKey('settings_diagnostics_report_bug_tile')),
      );
      await tester.tap(
        find.byKey(const ValueKey('settings_diagnostics_report_bug_tile')),
      );
      await tester.pumpAndSettle();
      expect(find.text(MekaarCopy.bugReportSheetTitle), findsOneWidget);
    });
  });

  group('Struktural & template issue', () {
    test('template_issue_tanpa_mode_sesi', () {
      final dir = Directory('.github/ISSUE_TEMPLATE');
      expect(dir.existsSync(), isTrue);
      for (final entity in dir.listSync()) {
        if (entity is! File) continue;
        final content = entity.readAsStringSync();
        expect(
          content.toLowerCase().contains('mode sesi'),
          isFalse,
          reason: 'Ditemukan Mode Sesi di ${entity.path}',
        );
      }

      final bugTemplate =
          File('.github/ISSUE_TEMPLATE/laporan_bug.md').readAsStringSync();
      expect(bugTemplate, contains('Peringatan Keamanan'));
      expect(bugTemplate, contains('menyensor data pribadi'));
      final cfg = File('.github/ISSUE_TEMPLATE/config.yml').readAsStringSync();
      expect(cfg, contains('blank_issues_enabled: false'));
      expect(cfg, contains('security/advisories/new'));
    });

    test('kode baru bebas cabang mode sesi dan URL issues/new terpusat', () {
      for (final path in const [
        'lib/core/utils/bug_report_builder.dart',
        'lib/core/widgets/mekaar_bug_report_sheet.dart',
      ]) {
        final src = File(path).readAsStringSync();
        expect(src.contains('VaultSpace'), isFalse, reason: path);
        expect(src.contains('vaultSpace'), isFalse, reason: path);
        expect(src.contains('isGuest'), isFalse, reason: path);
        expect(src.contains('isDecoy'), isFalse, reason: path);
        expect(src.contains('issues/new'), isFalse, reason: path);
      }
      final publicUrls = File('lib/core/constants/public_urls.dart').readAsStringSync();
      expect(publicUrls, contains('/issues/new'));
    });
  });
}
