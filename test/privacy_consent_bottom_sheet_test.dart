import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/public_urls.dart';
import 'package:mekaar_chat/core/utils/public_url_launcher.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/privacy_consent_service.dart';
import 'package:mekaar_chat/data/services/whats_new_feed_service.dart';
import 'package:mekaar_chat/features/auth/screens/login_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final launchedUrls = <Uri>[];
  late Map<String, String> fakeSecureStore;

  PrivacyConsentService makeService({
    bool failSecureWrite = false,
    bool failPrefsWrite = false,
    Future<SharedPreferences> Function()? prefsOverride,
  }) {
    return PrivacyConsentService.forTest(
      secureWrite: (key, value) async {
        if (failSecureWrite) throw Exception('secure write failed');
        fakeSecureStore[key] = value;
      },
      secureRead: (key) async => fakeSecureStore[key],
      secureDelete: (key) async => fakeSecureStore.remove(key),
      prefsProvider: prefsOverride ??
          (failPrefsWrite
              ? () async => throw Exception('prefs unavailable')
              : SharedPreferences.getInstance),
    );
  }

  setUp(() async {
    fakeSecureStore = {};
    SharedPreferences.setMockInitialValues({});
    PrivacyConsentService.testInstanceOverride = makeService();
    await PrivacyConsentService.instance.clearConsent();
    launchedUrls.clear();
    MekaarPublicUrlLauncher.testLaunchOverride = (uri) async {
      launchedUrls.add(uri);
      return true;
    };
  });

  tearDown(() {
    PrivacyConsentService.testInstanceOverride = null;
    MekaarPublicUrlLauncher.testLaunchOverride = null;
  });

  group('PrivacyConsentService Unit Tests (ber-versi & fail-closed)', () {
    test('consent_mencatat_versi_syarat_dan_privasi_bersama_timestamp', () async {
      final svc = PrivacyConsentService.instance;
      expect(await svc.hasConsented(), isFalse);
      expect(await svc.getConsentRecord(), isNull);
      expect(await svc.getConsentTimestamp(), isNull);

      final testTime = DateTime.parse('2026-12-27T10:00:00Z');
      await svc.recordConsent(timestamp: testTime);

      expect(await svc.hasConsented(), isTrue);
      final record = await svc.getConsentRecord();
      expect(record, isNotNull);
      expect(record!.timestamp, testTime.toIso8601String());
      expect(record.termsVersion, MekaarPublicUrls.currentTermsVersion);
      expect(record.privacyVersion, MekaarPublicUrls.currentPrivacyVersion);
      expect(await svc.getConsentTimestamp(), testTime.toIso8601String());

      // Tidak menulis kunci lama privacy_consent_timestamp
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey(PrivacyConsentService.keyConsentTimestamp), isFalse);
      expect(
        fakeSecureStore.containsKey(PrivacyConsentService.keyConsentTimestamp),
        isFalse,
      );
      expect(prefs.containsKey(PrivacyConsentService.keyConsentRecord), isTrue);
      expect(
        fakeSecureStore.containsKey(PrivacyConsentService.keyConsentRecord),
        isTrue,
      );

      await svc.clearConsent();
      expect(await svc.hasConsented(), isFalse);
      expect(await svc.getConsentRecord(), isNull);
      expect(await svc.getConsentTimestamp(), isNull);
      expect(prefs.containsKey(PrivacyConsentService.keyConsentRecord), isFalse);
      expect(
        fakeSecureStore.containsKey(PrivacyConsentService.keyConsentRecord),
        isFalse,
      );
    });

    test('consent_lama_tanpa_versi_diminta_setuju_lagi', () async {
      const legacyTs = '2026-10-01T08:00:00.000Z';
      SharedPreferences.setMockInitialValues({
        PrivacyConsentService.keyConsentTimestamp: legacyTs,
      });
      fakeSecureStore[PrivacyConsentService.keyConsentTimestamp] = legacyTs;

      final svc = PrivacyConsentService.instance;
      expect(await svc.hasConsented(), isFalse);
      expect(await svc.getConsentRecord(), isNull);
      expect(await svc.getConsentTimestamp(), legacyTs);

      // Pastikan tidak di-backfill diam-diam ke kunci baru
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey(PrivacyConsentService.keyConsentRecord), isFalse);
      expect(
        fakeSecureStore.containsKey(PrivacyConsentService.keyConsentRecord),
        isFalse,
      );

      // clearConsent() menghapus kunci baru dan kunci lama di kedua penyimpanan
      await svc.clearConsent();
      expect(prefs.containsKey(PrivacyConsentService.keyConsentTimestamp), isFalse);
      expect(
        fakeSecureStore.containsKey(PrivacyConsentService.keyConsentTimestamp),
        isFalse,
      );
    });

    test('consent_versi_berbeda_tidak_dianggap_setuju', () async {
      final prefs = await SharedPreferences.getInstance();
      final svc = PrivacyConsentService.instance;
      final cases = <String>[
        jsonEncode({
          'timestamp': '2026-12-27T10:00:00.000Z',
          'termsVersion': '0.9',
          'privacyVersion': MekaarPublicUrls.currentPrivacyVersion,
        }),
        jsonEncode({
          'timestamp': '2026-12-27T10:00:00.000Z',
          'termsVersion': '2.0',
          'privacyVersion': MekaarPublicUrls.currentPrivacyVersion,
        }),
        jsonEncode({
          'timestamp': '2026-12-27T10:00:00.000Z',
          'termsVersion': MekaarPublicUrls.currentTermsVersion,
          'privacyVersion': '0.9',
        }),
        jsonEncode({
          'timestamp': '2026-12-27T10:00:00.000Z',
          'termsVersion': MekaarPublicUrls.currentTermsVersion,
          'privacyVersion': '2.0',
        }),
        '{broken-json',
        jsonEncode({
          'timestamp': '2026-12-27T10:00:00.000Z',
          'termsVersion': MekaarPublicUrls.currentTermsVersion,
        }),
      ];

      for (final raw in cases) {
        await prefs.setString(PrivacyConsentService.keyConsentRecord, raw);
        fakeSecureStore[PrivacyConsentService.keyConsentRecord] = raw;
        expect(await svc.hasConsented(), isFalse, reason: 'Harus false untuk: $raw');
      }
    });

    test('toleransi kegagalan satu penyimpanan & catatan ber-versi didahulukan', () async {
      const staleTs = '2026-09-01T00:00:00.000Z';
      final newTs = DateTime.parse('2026-12-28T00:00:00Z');
      SharedPreferences.setMockInitialValues({
        PrivacyConsentService.keyConsentTimestamp: staleTs,
      });

      // Prefs gagal tulis -> secure berhasil
      final svcSecureOnly = makeService(failPrefsWrite: true);
      await svcSecureOnly.recordConsent(timestamp: newTs);

      // Baca lewat service normal (prefs punya timestamp lama, secure punya catatan baru)
      final reader = makeService();
      expect(await reader.hasConsented(), isTrue);
      expect(await reader.getConsentTimestamp(), newTs.toIso8601String());

      // Secure gagal tulis -> prefs berhasil
      fakeSecureStore.clear();
      final svcPrefsOnly = makeService(failSecureWrite: true);
      await svcPrefsOnly.recordConsent(timestamp: newTs);
      expect(await reader.hasConsented(), isTrue);
      expect(await reader.getConsentTimestamp(), newTs.toIso8601String());
    });

    test('kedua penyimpanan gagal -> melempar exception tanpa catatan separuh', () async {
      final failingSvc = makeService(
        failSecureWrite: true,
        failPrefsWrite: true,
      );
      await expectLater(
        () => failingSvc.recordConsent(),
        throwsA(isA<PrivacyConsentStorageException>()),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey(PrivacyConsentService.keyConsentRecord), isFalse);
      expect(prefs.containsKey(PrivacyConsentService.keyConsentTimestamp), isFalse);
      expect(fakeSecureStore, isEmpty);
    });
  });

  group('MekaarPublicUrls Unit Tests', () {
    test('memetakan seluruh halaman ID dan EN beserta anchor secara akurat', () {
      expect(MekaarPublicUrls.githubRepo, 'https://github.com/tholeteplok/Mekaar-chat');
      expect(
        MekaarPublicUrls.home().toString(),
        'https://tholeteplok.github.io/Mekaar-chat/',
      );
      expect(
        MekaarPublicUrls.home(english: true).toString(),
        'https://tholeteplok.github.io/Mekaar-chat/en/',
      );
      expect(
        MekaarPublicUrls.permissions().toString(),
        'https://tholeteplok.github.io/Mekaar-chat/privasi/#perizinan',
      );
      expect(
        MekaarPublicUrls.permissions(english: true).toString(),
        'https://tholeteplok.github.io/Mekaar-chat/en/privacy/#permissions',
      );
      expect(
        MekaarPublicUrls.diagnosticsPolicy().toString(),
        'https://tholeteplok.github.io/Mekaar-chat/privasi/#diagnostik',
      );
      expect(
        MekaarPublicUrls.privacyLimits().toString(),
        'https://tholeteplok.github.io/Mekaar-chat/privasi/#batas',
      );
      expect(
        MekaarPublicUrls.terms().toString(),
        'https://tholeteplok.github.io/Mekaar-chat/syarat/',
      );
      expect(
        MekaarPublicUrls.deleteAccountGuide().toString(),
        'https://tholeteplok.github.io/Mekaar-chat/hapus-akun/',
      );
    });
  });

  group('WhatsNewFeedService upgrade-only auto-show', () {
    test(
      'fresh install tidak auto-open; upgrade dari versi lama baru auto-open sekali',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('wn_upgrade_test_');
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final service = WhatsNewFeedService(
          cacheDirProvider: () async => tempDir,
        );

        final fresh = await service.isAutoShowEligibleOnUpgrade(
          installedVersion: '2.16.11',
          releaseVersion: '2.16.11',
          space: VaultSpace.master,
        );
        expect(fresh, isFalse);

        final sameVersion = await service.isAutoShowEligibleOnUpgrade(
          installedVersion: '2.16.11',
          releaseVersion: '2.16.11',
          space: VaultSpace.master,
        );
        expect(sameVersion, isFalse);

        final upgraded = await service.isAutoShowEligibleOnUpgrade(
          installedVersion: '3.0.0',
          releaseVersion: '3.0.0',
          space: VaultSpace.master,
        );
        expect(upgraded, isTrue);

        await service.markAutoShown(
          releaseVersion: '3.0.0',
          space: VaultSpace.master,
          installedVersion: '3.0.0',
        );

        final afterShown = await service.isAutoShowEligibleOnUpgrade(
          installedVersion: '3.0.0',
          releaseVersion: '3.0.0',
          space: VaultSpace.master,
        );
        expect(afterShown, isFalse);
      },
    );
  });

  group('LoginScreen tautan legal & gagal simpan consent', () {
    testWidgets(
      'tautan Syarat Layanan dan Kebijakan Privasi membuka URL resmi GitHub Pages',
      (tester) async {
        await tester.pumpWidget(
          const ProviderScope(
            child: MaterialApp(home: LoginScreen()),
          ),
        );
        await tester.pumpAndSettle();

        await tester.ensureVisible(find.text('Daftar'));
        await tester.tap(find.text('Daftar'));
        await tester.pumpAndSettle();

        final termsLink = find.byKey(const ValueKey('auth_terms_link'));
        final privacyLink = find.byKey(const ValueKey('auth_privacy_link'));

        await tester.ensureVisible(termsLink);
        await tester.tap(termsLink);
        await tester.pumpAndSettle();

        await tester.ensureVisible(privacyLink);
        await tester.tap(privacyLink);
        await tester.pumpAndSettle();

        expect(
          launchedUrls,
          equals([MekaarPublicUrls.terms(), MekaarPublicUrls.privacy()]),
        );
      },
    );

    testWidgets(
      'gagal simpan consent di kedua penyimpanan menampilkan error jujur dan tidak mendaftar',
      (tester) async {
        PrivacyConsentService.testInstanceOverride = makeService(
          failSecureWrite: true,
          failPrefsWrite: true,
        );

        await tester.pumpWidget(
          const ProviderScope(
            child: MaterialApp(home: LoginScreen()),
          ),
        );
        await tester.pumpAndSettle();

        await tester.ensureVisible(find.text('Daftar'));
        await tester.tap(find.text('Daftar'));
        await tester.pumpAndSettle();

        final fields = find.byType(TextFormField);
        await tester.enterText(fields.at(0), 'uji_consent');
        await tester.enterText(fields.at(1), 'uji_consent@example.test');
        await tester.enterText(fields.at(2), 'rahasia123');

        final checkbox = find.byKey(const ValueKey('auth_terms_checkbox'));
        await tester.ensureVisible(checkbox);
        await tester.tap(checkbox);
        await tester.pumpAndSettle();

        final submitBtn = find.byType(ElevatedButton).first;
        await tester.ensureVisible(submitBtn);
        await tester.tap(submitBtn);
        await tester.pumpAndSettle();

        expect(
          find.text('Gagal menyimpan persetujuan privasi di perangkat. Coba lagi.'),
          findsOneWidget,
        );
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.containsKey(PrivacyConsentService.keyConsentRecord), isFalse);
        expect(prefs.containsKey(PrivacyConsentService.keyConsentTimestamp), isFalse);
      },
    );
  });

  group('Guardrail struktural: versi dokumen, jargon, consent PIN & izin SOS', () {
    test('literal versi dokumen hanya berada di MekaarPublicUrls', () {
      for (final path in const [
        'lib/data/services/privacy_consent_service.dart',
        'lib/features/auth/screens/login_screen.dart',
        'lib/features/auth/screens/pin_screen.dart',
      ]) {
        final src = File(path).readAsStringSync();
        expect(src.contains("'1.0'"), isFalse, reason: 'Jangan hardcode versi di $path');
      }
      final publicUrls =
          File('lib/core/constants/public_urls.dart').readAsStringSync();
      expect(publicUrls, contains('currentTermsVersion'));
      expect(publicUrls, contains('currentPrivacyVersion'));
    });

    test('tidak ada sisa jargon zero-knowledge di permukaan aplikasi utama', () {
      for (final path in const [
        'lib/features/settings/screens/about_mekaar_screen.dart',
        'lib/core/constants/strings.dart',
        'lib/features/guardian/screens/guardian_detail_screen.dart',
      ]) {
        final src = File(path).readAsStringSync().toLowerCase();
        expect(src.contains('zero-knowledge'), isFalse, reason: path);
        expect(src.contains('zero knowledge'), isFalse, reason: path);
      }
    });

    test('pin_screen meminta konfirmasi eksplisit sebelum recordConsent()', () {
      final src =
          File('lib/features/auth/screens/pin_screen.dart').readAsStringSync();
      expect(src, contains('PrivacyConsentService.instance.hasConsented()'));
      expect(src, contains('MekaarDialog.showConfirmation<bool>'));
      expect(src, contains('await PrivacyConsentService.instance.recordConsent()'));
      expect(
        src.contains('unawaited(PrivacyConsentService.instance.recordConsent())'),
        isFalse,
      );
    });

    test('izin SOS aktif di Guardian & Pengaturan, bukan auto-popup di ChatList', () {
      final guardianSrc = File(
        'lib/features/guardian/screens/guardian_list_screen.dart',
      ).readAsStringSync();
      final settingsSrc = File(
        'lib/features/settings/screens/settings_screen.dart',
      ).readAsStringSync();
      final chatListSrc = File(
        'lib/features/chat/screens/chat_list_screen.dart',
      ).readAsStringSync();

      expect(guardianSrc, contains('PermissionsHelper.hasAllSOSPermissions()'));
      expect(guardianSrc, contains('PermissionsHelper.requestSOSPermissions()'));
      expect(settingsSrc, contains('PermissionsHelper.hasAllSOSPermissions()'));
      expect(settingsSrc, contains('PermissionsHelper.requestSOSPermissions()'));
      expect(chatListSrc.contains('requestSOSPermissions'), isFalse);
      expect(chatListSrc.contains('hasAllSOSPermissions'), isFalse);
    });
  });
}
