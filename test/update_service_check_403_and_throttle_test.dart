import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/update_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final updateService = UpdateService();
  final fixedNowUtc = DateTime.parse('2026-12-06T12:00:00Z');

  String buildSampleReleaseJson({
    String tagName = 'v2.0.0+10',
    String publishedAt = '2026-12-06T10:00:00Z',
  }) {
    return jsonEncode({
      'tag_name': tagName,
      'name': 'Mekaar $tagName',
      'body': 'Catatan rilis uji coba #17',
      'html_url': 'https://github.com/tholeteplok/Mekaar_chat/releases/tag/$tagName',
      'published_at': publishedAt,
      'assets': [
        {
          'name': 'Mekaar-arm64-v8a.apk',
          'browser_download_url':
              'https://github.com/tholeteplok/Mekaar_chat/releases/download/$tagName/Mekaar-arm64-v8a.apk',
          'size': 25000000,
        },
      ],
    });
  }

  group('#17 Edge Function Proxy & U-05 Fallback Integrity', () {
    test('EF HTTP 200 sukses mem-bypass panggilan GitHub langsung', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      var githubCalls = 0;

      final info = await updateService.checkForUpdate(
        currentVersionOverride: '1.9.0+9',
        supportedAbisOverride: const ['arm64-v8a'],
        packageNameOverride: UpdateService.productionPackageName,
        isAndroidOverride: true,
        policyFetcherOverride: () async => null,
        edgeFunctionFetcherOverride: () async => ReleaseFetchResult(
          statusCode: 200,
          body: buildSampleReleaseJson(),
        ),
        githubFetcherOverride: () async {
          githubCalls++;
          return const ReleaseFetchResult(statusCode: 500, body: '');
        },
        prefsOverride: prefs,
        nowOverride: fixedNowUtc,
      );

      expect(githubCalls, 0);
      expect(info.errorMessage, isNull);
      expect(info.hasUpdate, isTrue);
      expect(info.latestVersion, 'v2.0.0+10');
      expect(prefs.getString(UpdateService.prefLastReleaseCheckedAtKey),
          fixedNowUtc.toIso8601String());
    });

    test('EF melempar exception atau 502 jatuh kembali ke GitHub direct API',
        () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      var githubCalls = 0;

      final infoFromException = await updateService.checkForUpdate(
        currentVersionOverride: '1.9.0+9',
        supportedAbisOverride: const ['arm64-v8a'],
        packageNameOverride: UpdateService.productionPackageName,
        isAndroidOverride: true,
        policyFetcherOverride: () async => null,
        edgeFunctionFetcherOverride: () async {
          throw Exception('EF unreachable');
        },
        githubFetcherOverride: () async {
          githubCalls++;
          return ReleaseFetchResult(
            statusCode: 200,
            body: buildSampleReleaseJson(tagName: 'v2.1.0+11'),
          );
        },
        prefsOverride: prefs,
        nowOverride: fixedNowUtc,
      );

      expect(githubCalls, 1);
      expect(infoFromException.errorMessage, isNull);
      expect(infoFromException.hasUpdate, isTrue);
      expect(infoFromException.latestVersion, 'v2.1.0+11');
    });

    test('U-05: EF 502 & GitHub 500 wajib mengembalikan error (bukan up-to-date)',
        () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();

      final info = await updateService.checkForUpdate(
        currentVersionOverride: '1.9.0+9',
        supportedAbisOverride: const ['arm64-v8a'],
        packageNameOverride: UpdateService.productionPackageName,
        isAndroidOverride: true,
        policyFetcherOverride: () async => null,
        edgeFunctionFetcherOverride: () async =>
            const ReleaseFetchResult(statusCode: 502, body: '{"error":"bad"}'),
        githubFetcherOverride: () async =>
            const ReleaseFetchResult(statusCode: 500, body: 'Internal Error'),
        prefsOverride: prefs,
        nowOverride: fixedNowUtc,
      );

      expect(info.hasUpdate, isFalse);
      expect(info.errorMessage, isNotNull);
      expect(info.errorMessage, contains('Gagal memeriksa pembaruan'));
    });
  });

  group('#17 HTTP 403 / 429 Friendly Rate Limit Message', () {
    test('HTTP 403 rate-limit dengan X-RateLimit-Reset menampilkan sisa menit',
        () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final resetEpochSeconds =
          fixedNowUtc.add(const Duration(minutes: 12)).millisecondsSinceEpoch ~/
              1000;

      final info = await updateService.checkForUpdate(
        currentVersionOverride: '1.9.0+9',
        supportedAbisOverride: const ['arm64-v8a'],
        packageNameOverride: UpdateService.productionPackageName,
        isAndroidOverride: true,
        policyFetcherOverride: () async => null,
        edgeFunctionFetcherOverride: () async => null,
        githubFetcherOverride: () async => ReleaseFetchResult(
          statusCode: 403,
          headers: {
            'X-RateLimit-Remaining': '0',
            'X-RateLimit-Reset': '$resetEpochSeconds',
          },
          body: '{"message":"API rate limit exceeded"}',
        ),
        prefsOverride: prefs,
        nowOverride: fixedNowUtc,
      );

      expect(info.hasUpdate, isFalse);
      expect(info.errorMessage, isNotNull);
      expect(info.errorMessage, contains('12 menit'));
      expect(info.errorMessage, contains('12 menit'));
    });

    test('HTTP 403 body rate limit tanpa header reset & HTTP 429 tetap ramah',
        () {
      final msg403Body = UpdateService.formatHttpErrorMessage(
        statusCode: 403,
        responseBody: '{"message": "API rate limit exceeded for 1.2.3.4"}',
        nowOverride: fixedNowUtc,
      );
      expect(msg403Body, contains('Server pembaruan sibuk'));

      final msg429 = UpdateService.formatHttpErrorMessage(
        statusCode: 429,
        nowOverride: fixedNowUtc,
      );
      expect(msg429, contains('Server pembaruan sibuk'));
      expect(msg429, contains('Server pembaruan sibuk'));
    });

    test('HTTP 403 non-rate-limit tidak mengklaim rate limit', () {
      final msg = UpdateService.formatHttpErrorMessage(
        statusCode: 403,
        headers: const {'x-ratelimit-remaining': '58'},
        responseBody: '{"message":"Forbidden by firewall"}',
        nowOverride: fixedNowUtc,
      );

      expect(msg.toLowerCase(), contains('ditolak'));
      expect(msg.toLowerCase(), isNot(contains('sibuk')));
    });

    test('403_non_rate_limit_tidak_mengklaim_sibuk dan matriks rate-limit vs reset',
        () {
      final resetEpochSeconds =
          (fixedNowUtc.add(const Duration(minutes: 7)).millisecondsSinceEpoch ~/
                  1000)
              .toString();

      final cases = <({
        String label,
        int statusCode,
        Map<String, String> headers,
        String? body,
        bool expectBusy,
        bool expectMinutes,
      })>[
        (
          label: '403 header remaining=0 tanpa reset',
          statusCode: 403,
          headers: const {'x-ratelimit-remaining': '0'},
          body: null,
          expectBusy: true,
          expectMinutes: false,
        ),
        (
          label: '403 header remaining=0 dengan reset',
          statusCode: 403,
          headers: {
            'x-ratelimit-remaining': '0',
            'X-RateLimit-Reset': resetEpochSeconds,
          },
          body: null,
          expectBusy: true,
          expectMinutes: true,
        ),
        (
          label: '403 body rate limit tanpa reset',
          statusCode: 403,
          headers: const {},
          body: '{"message":"API rate limit exceeded"}',
          expectBusy: true,
          expectMinutes: false,
        ),
        (
          label: '403 body rate limit dengan reset',
          statusCode: 403,
          headers: {'X-RateLimit-Reset': resetEpochSeconds},
          body: '{"message":"API rate limit exceeded"}',
          expectBusy: true,
          expectMinutes: true,
        ),
        (
          label: '403 abuse detection tanpa reset',
          statusCode: 403,
          headers: const {},
          body: '{"message":"You have triggered an abuse detection mechanism"}',
          expectBusy: true,
          expectMinutes: false,
        ),
        (
          label: '403 abuse detection dengan reset',
          statusCode: 403,
          headers: {'X-RateLimit-Reset': resetEpochSeconds},
          body: '{"message":"You have triggered an abuse detection mechanism"}',
          expectBusy: true,
          expectMinutes: true,
        ),
        (
          label: '403 non-rate-limit tanpa reset',
          statusCode: 403,
          headers: const {'x-ratelimit-remaining': '42'},
          body: '{"message":"Forbidden"}',
          expectBusy: false,
          expectMinutes: false,
        ),
        (
          label: '403 non-rate-limit dengan reset',
          statusCode: 403,
          headers: {
            'x-ratelimit-remaining': '42',
            'X-RateLimit-Reset': resetEpochSeconds,
          },
          body: '{"message":"Forbidden"}',
          expectBusy: false,
          expectMinutes: false,
        ),
        (
          label: '429 tanpa reset',
          statusCode: 429,
          headers: const {},
          body: null,
          expectBusy: true,
          expectMinutes: false,
        ),
        (
          label: '429 dengan reset',
          statusCode: 429,
          headers: {'X-RateLimit-Reset': resetEpochSeconds},
          body: null,
          expectBusy: true,
          expectMinutes: true,
        ),
      ];

      for (final c in cases) {
        final msg = UpdateService.formatHttpErrorMessage(
          statusCode: c.statusCode,
          headers: c.headers,
          responseBody: c.body,
          nowOverride: fixedNowUtc,
        );
        if (c.expectBusy) {
          expect(msg.toLowerCase(), contains('sibuk'), reason: c.label);
          if (c.expectMinutes) {
            expect(msg, contains('7 menit'), reason: c.label);
          } else {
            expect(msg, isNot(contains('menit')), reason: c.label);
          }
        } else {
          expect(msg.toLowerCase(), contains('ditolak'), reason: c.label);
          expect(msg.toLowerCase(), isNot(contains('sibuk')), reason: c.label);
        }
      }
    });
  });

  group('#17 Auto-Check 5m Throttle', () {
    test('Mengizinkan saat belum pernah cek, menahan <5m, mengizinkan >=5m',
        () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();

      expect(
        await updateService.shouldRunAutomaticUpdateCheck(
          prefsOverride: prefs,
          nowOverride: fixedNowUtc,
        ),
        isTrue,
      );

      await prefs.setString(
        UpdateService.prefLastReleaseCheckedAtKey,
        fixedNowUtc.toIso8601String(),
      );

      expect(
        await updateService.shouldRunAutomaticUpdateCheck(
          prefsOverride: prefs,
          nowOverride: fixedNowUtc.add(const Duration(minutes: 4, seconds: 59)),
        ),
        isFalse,
      );

      expect(
        await updateService.shouldRunAutomaticUpdateCheck(
          prefsOverride: prefs,
          nowOverride: fixedNowUtc.add(const Duration(minutes: 5)),
        ),
        isTrue,
      );
    });

    test('HTTP 404 mencatat timestamp sehingga auto-check berikutnya di-throttle 5 menit lalu aktif lagi',
        () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();

      final info = await updateService.checkForUpdate(
        currentVersionOverride: '1.9.0+9',
        supportedAbisOverride: const ['arm64-v8a'],
        packageNameOverride: UpdateService.productionPackageName,
        isAndroidOverride: true,
        policyFetcherOverride: () async => null,
        edgeFunctionFetcherOverride: () async =>
            const ReleaseFetchResult(statusCode: 404, body: ''),
        githubFetcherOverride: () async =>
            const ReleaseFetchResult(statusCode: 500, body: ''),
        prefsOverride: prefs,
        nowOverride: fixedNowUtc,
      );

      expect(info.errorMessage, isNull);
      expect(info.hasUpdate, isFalse);
      expect(
        await updateService.shouldRunAutomaticUpdateCheck(
          prefsOverride: prefs,
          nowOverride: fixedNowUtc.add(const Duration(minutes: 3)),
        ),
        isFalse,
      );
      expect(
        await updateService.shouldRunAutomaticUpdateCheck(
          prefsOverride: prefs,
          nowOverride: fixedNowUtc.add(const Duration(minutes: 6)),
        ),
        isTrue,
      );
    });
  });
}
