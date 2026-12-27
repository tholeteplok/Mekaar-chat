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

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await PrivacyConsentService.instance.clearConsent();
    launchedUrls.clear();
    MekaarPublicUrlLauncher.testLaunchOverride = (uri) async {
      launchedUrls.add(uri);
      return true;
    };
  });

  tearDown(() {
    MekaarPublicUrlLauncher.testLaunchOverride = null;
  });

  group('PrivacyConsentService Unit Tests', () {
    test('recordConsent menyimpan timestamp ISO-8601 dan clearConsent menghapusnya',
        () async {
      expect(await PrivacyConsentService.instance.hasConsented(), isFalse);
      expect(await PrivacyConsentService.instance.getConsentTimestamp(), isNull);

      final testTime = DateTime.parse('2026-12-27T10:00:00Z');
      await PrivacyConsentService.instance.recordConsent(timestamp: testTime);

      expect(await PrivacyConsentService.instance.hasConsented(), isTrue);
      expect(
        await PrivacyConsentService.instance.getConsentTimestamp(),
        testTime.toIso8601String(),
      );

      await PrivacyConsentService.instance.clearConsent();
      expect(await PrivacyConsentService.instance.hasConsented(), isFalse);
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

        // Fresh install -> false dan mencatat baseline versi
        final fresh = await service.isAutoShowEligibleOnUpgrade(
          installedVersion: '2.16.11',
          releaseVersion: '2.16.11',
          space: VaultSpace.master,
        );
        expect(fresh, isFalse);

        // Buka ulang pada versi yang sama -> tetap false
        final sameVersion = await service.isAutoShowEligibleOnUpgrade(
          installedVersion: '2.16.11',
          releaseVersion: '2.16.11',
          space: VaultSpace.master,
        );
        expect(sameVersion, isFalse);

        // Upgrade ke 3.0.0 -> true sekali sampai markAutoShown dipanggil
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

  group('LoginScreen tautan legal eksternal', () {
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
  });

  group('Guardrail struktural: jargon, consent PIN & izin SOS just-in-time', () {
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
