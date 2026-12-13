import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/mekaar_update_bottom_sheet.dart';
import 'package:mekaar_chat/data/services/update_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('U-04 Mandatory Update Policy Tests', () {
    final updateService = UpdateService();

    test('Policy null atau current >= minSupported menghasilkan opsional', () {
      expect(
        updateService.evaluateIsMandatory(
          currentVersion: '1.2.0+5',
          policy: null,
        ),
        isFalse,
      );

      const equalPolicy = AppUpdatePolicy(minSupportedVersion: '1.2.0+5');
      expect(
        updateService.evaluateIsMandatory(
          currentVersion: '1.2.0+5',
          policy: equalPolicy,
        ),
        isFalse,
      );
      expect(
        updateService.evaluateIsMandatory(
          currentVersion: '1.3.0+6',
          policy: equalPolicy,
        ),
        isFalse,
      );
    });

    test('Current < minSupported tanpa grace period bersifat wajib', () {
      final policy = AppUpdatePolicy.fromJson(const {
        'min_supported_version': '1.2.0+1',
        'grace_period_until': '',
        'mandatory_notice': 'Wajib perbarui demi keamanan enkripsi.',
      });

      expect(policy.mandatoryNotice, 'Wajib perbarui demi keamanan enkripsi.');
      expect(policy.gracePeriodUntil, isNull);
      expect(
        updateService.evaluateIsMandatory(
          currentVersion: '1.1.9+9',
          policy: policy,
        ),
        isTrue,
      );
    });

    test('Grace period menunda status wajib hingga batas waktu terlewati', () {
      final policy = AppUpdatePolicy.fromJson(const {
        'min_supported_version': '2.0.0+1',
        'grace_period_until': '2026-12-10T00:00:00Z',
      });

      expect(
        updateService.evaluateIsMandatory(
          currentVersion: '1.9.0+1',
          policy: policy,
          nowOverride: DateTime.utc(2026, 12, 9, 23, 59, 59),
        ),
        isFalse,
      );

      expect(
        updateService.evaluateIsMandatory(
          currentVersion: '1.9.0+1',
          policy: policy,
          nowOverride: DateTime.utc(2026, 12, 10, 0, 0, 0),
        ),
        isTrue,
      );
    });
  });

  group('U-05 Anti-Freeze & Anti-Replay Release Metadata Tests', () {
    final updateService = UpdateService();
    final baseNow = DateTime.utc(2026, 12, 3, 12, 0, 0);

    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('Menerima rilis maju monotonik dan merekam highest seen', () async {
      final prefs = await SharedPreferences.getInstance();

      final err1 = await updateService.validateAndRecordReleaseMetadata(
        releaseVersion: 'v1.1.0+2',
        publishedAt: DateTime.utc(2026, 12, 1, 10, 0, 0),
        nowOverride: baseNow,
        prefsOverride: prefs,
      );
      expect(err1, isNull);
      expect(
        prefs.getString(UpdateService.prefHighestSeenVersionKey),
        '1.1.0+2',
      );

      final err2 = await updateService.validateAndRecordReleaseMetadata(
        releaseVersion: 'v1.2.0+3',
        publishedAt: DateTime.utc(2026, 12, 3, 8, 0, 0),
        nowOverride: baseNow,
        prefsOverride: prefs,
      );
      expect(err2, isNull);
      expect(
        prefs.getString(UpdateService.prefHighestSeenVersionKey),
        '1.2.0+3',
      );
    });

    test('Menolak replay / rollback ke versi lebih rendah dari highest seen',
        () async {
      final prefs = await SharedPreferences.getInstance();

      await updateService.validateAndRecordReleaseMetadata(
        releaseVersion: '1.5.0+10',
        publishedAt: DateTime.utc(2026, 12, 2, 10, 0, 0),
        nowOverride: baseNow,
        prefsOverride: prefs,
      );

      final rollbackErr = await updateService.validateAndRecordReleaseMetadata(
        releaseVersion: '1.4.9+9',
        publishedAt: DateTime.utc(2026, 12, 3, 10, 0, 0),
        nowOverride: baseNow,
        prefsOverride: prefs,
      );
      expect(rollbackErr, isNotNull);
      expect(rollbackErr, contains('rollback'));
    });

    test('Menolak timestamp published_at yang mundur', () async {
      final prefs = await SharedPreferences.getInstance();

      await updateService.validateAndRecordReleaseMetadata(
        releaseVersion: '1.5.0+10',
        publishedAt: DateTime.utc(2026, 12, 3, 10, 0, 0),
        nowOverride: baseNow,
        prefsOverride: prefs,
      );

      final replayErr = await updateService.validateAndRecordReleaseMetadata(
        releaseVersion: '1.5.0+10',
        publishedAt: DateTime.utc(2026, 11, 20, 10, 0, 0),
        nowOverride: baseNow,
        prefsOverride: prefs,
      );
      expect(replayErr, isNotNull);
      expect(replayErr, contains('Timestamp'));
    });

    test('Menolak metadata beku (freeze) di bawah minSupportedVersion', () async {
      final prefs = await SharedPreferences.getInstance();

      final freezeErr = await updateService.validateAndRecordReleaseMetadata(
        releaseVersion: '1.3.0+1',
        publishedAt: DateTime.utc(2026, 12, 3, 9, 0, 0),
        minSupportedVersion: '1.4.0+1',
        nowOverride: baseNow,
        prefsOverride: prefs,
      );
      expect(freezeErr, isNotNull);
      expect(freezeErr, contains('freeze'));
    });

    test('Menolak metadata terbit usang (> 180 hari) atau terlalu jauh di masa depan',
        () async {
      final prefs = await SharedPreferences.getInstance();

      final staleErr = await updateService.validateAndRecordReleaseMetadata(
        releaseVersion: '1.1.0+1',
        publishedAt: DateTime.utc(2026, 5, 1, 0, 0, 0),
        nowOverride: baseNow,
        prefsOverride: prefs,
      );
      expect(staleErr, isNotNull);
      expect(staleErr, contains('180 hari'));

      final futureErr = await updateService.validateAndRecordReleaseMetadata(
        releaseVersion: '1.1.0+1',
        publishedAt: baseNow.add(const Duration(days: 3)),
        nowOverride: baseNow,
        prefsOverride: prefs,
      );
      expect(futureErr, isNotNull);
      expect(futureErr, contains('masa depan'));
    });
  });

  group('U-08 Persistent 12-Hour Cooldown Tests', () {
    final updateService = UpdateService();
    final t0 = DateTime.utc(2026, 12, 3, 12, 0, 0);

    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('Cooldown menunda versi yang sama selama 12 jam dan gugur tepat di jam ke-12',
        () async {
      final prefs = await SharedPreferences.getInstance();

      await updateService.snoozeUpdatePrompt(
        releaseVersion: 'v1.2.0+5',
        nowOverride: t0,
        prefsOverride: prefs,
      );

      expect(
        await updateService.isUpdateSnoozed(
          releaseVersion: 'v1.2.0+5',
          nowOverride: t0.add(const Duration(hours: 11, minutes: 59)),
          prefsOverride: prefs,
        ),
        isTrue,
      );

      expect(
        await updateService.isUpdateSnoozed(
          releaseVersion: 'v1.2.0+5',
          nowOverride: t0.add(const Duration(hours: 12)),
          prefsOverride: prefs,
        ),
        isFalse,
      );
    });

    test('Versi lebih baru (setelah 10 menit) atau mode mandatory langsung mem-bypass cooldown 12 jam',
        () async {
      final prefs = await SharedPreferences.getInstance();

      await updateService.snoozeUpdatePrompt(
        releaseVersion: '1.2.0+5',
        nowOverride: t0,
        prefsOverride: prefs,
      );

      expect(
        await updateService.isUpdateSnoozed(
          releaseVersion: '1.3.0+6',
          nowOverride: t0.add(const Duration(minutes: 10)),
          prefsOverride: prefs,
        ),
        isFalse,
      );

      expect(
        await updateService.isUpdateSnoozed(
          releaseVersion: '1.2.0+5',
          isMandatory: true,
          nowOverride: t0.add(const Duration(minutes: 10)),
          prefsOverride: prefs,
        ),
        isFalse,
      );
    });
  });

  group('MekaarUpdateBottomSheet Mandatory vs Optional UX', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    testWidgets('Mode wajib menyembunyikan Ingatkan Nanti dan memblokir PopScope',
        (tester) async {
      const mandatoryInfo = AppUpdateInfo(
        hasUpdate: true,
        currentVersion: '1.0.0+1',
        latestVersion: 'v2.0.0',
        releaseName: 'MEKAAR v2.0.0',
        releaseNotes: 'fix: Patch keamanan krusial',
        downloadUrl: 'https://github.com/tholeteplok/Mekaar_chat/releases',
        htmlUrl: 'https://github.com/tholeteplok/Mekaar_chat/releases',
        isMandatory: true,
        minSupportedVersion: '1.5.0+1',
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      MekaarUpdateBottomSheet.show(
                        context: context,
                        info: mandatoryInfo,
                      );
                    },
                    child: const Text('Buka Sheet'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Buka Sheet'));
      await tester.pumpAndSettle();

      expect(find.text('Pembaruan Wajib Diperlukan'), findsOneWidget);
      expect(find.text('Perbarui Sekarang'), findsOneWidget);
      expect(find.text('Ingatkan Nanti'), findsNothing);

      final popScope = tester.widget<PopScope>(find.byType(PopScope).last);
      expect(popScope.canPop, isFalse);
    });

    testWidgets('Mode opsional menyimpan snooze saat Ingatkan Nanti ditekan',
        (tester) async {
      const optionalInfo = AppUpdateInfo(
        hasUpdate: true,
        currentVersion: '1.0.0+1',
        latestVersion: 'v1.1.0',
        releaseName: 'MEKAAR v1.1.0',
        releaseNotes: 'feat: Fitur baru',
        downloadUrl: 'https://github.com/tholeteplok/Mekaar_chat/releases',
        htmlUrl: 'https://github.com/tholeteplok/Mekaar_chat/releases',
        isMandatory: false,
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      MekaarUpdateBottomSheet.show(
                        context: context,
                        info: optionalInfo,
                      );
                    },
                    child: const Text('Buka Sheet'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Buka Sheet'));
      await tester.pumpAndSettle();

      expect(find.text('Pembaruan Tersedia'), findsOneWidget);
      expect(find.text('Ingatkan Nanti'), findsOneWidget);

      await tester.tap(find.text('Ingatkan Nanti'));
      await tester.pumpAndSettle();

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(UpdateService.prefSnoozedVersionKey), '1.1.0');
      expect(prefs.getString(UpdateService.prefSnoozeUntilKey), isNotNull);
    });
  });
}
