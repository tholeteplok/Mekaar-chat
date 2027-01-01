import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/guardian_model.dart';
import 'package:mekaar_chat/data/models/trip_model.dart';
import 'package:mekaar_chat/features/guardian/screens/sos_viewer_screen.dart';
import 'package:mekaar_chat/features/sos/providers/sos_provider.dart';

void main() {
  final fixedNow = DateTime.utc(2026, 12, 9, 12, 0, 0);

  group('SG-02: formatStaleLocationWarning & konfirmasi resume sesi lama', () {
    test('formatStaleLocationWarning mengembalikan null jika ping masih segar (<= 5 menit)', () {
      expect(
        formatStaleLocationWarning(
          DateTime.utc(2026, 12, 9, 11, 56, 0),
          now: fixedNow,
        ),
        isNull,
      );
      expect(formatStaleLocationWarning(null, now: fixedNow), isNull);
    });

    test('formatStaleLocationWarning menampilkan peringatan menit atau jam jika lokasi basi', () {
      final stale12Min = formatStaleLocationWarning(
        DateTime.utc(2026, 12, 9, 11, 48, 0),
        now: fixedNow,
      );
      expect(stale12Min, contains('12 menit lalu'));
      expect(stale12Min, contains('mungkin offline'));

      final stale2Hours = formatStaleLocationWarning(
        DateTime.parse('2026-12-09T17:00:00+07:00'), // 10:00Z -> 2 jam lalu
        now: fixedNow,
      );
      expect(stale2Hours, contains('2 jam lalu'));
    });

    test('shouldRequireSosResumeConfirmation mewajibkan konfirmasi >= 30 menit', () {
      expect(
        shouldRequireSosResumeConfirmation(
          startedAt: DateTime.utc(2026, 12, 9, 11, 45, 0),
          now: fixedNow,
        ),
        isFalse,
      );
      expect(
        shouldRequireSosResumeConfirmation(
          startedAt: DateTime.utc(2026, 12, 9, 11, 29, 0),
          now: fixedNow,
        ),
        isTrue,
      );
      expect(SOSState().needsResumeConfirmation, isFalse);
      expect(
        SOSState().copyWith(needsResumeConfirmation: true).needsResumeConfirmation,
        isTrue,
      );
    });
  });

  group('SG-01: computeTripDeadlineUtc & UserTrip deadlineAt', () {
    test('computeTripDeadlineUtc menghitung deadline UTC dari expectedTime + gracePeriodMinutes', () {
      final ref = DateTime.utc(2026, 12, 9, 8, 0, 0);
      final base = computeTripDeadlineUtc(
        expectedTime: '17:00',
        gracePeriodMinutes: 0,
        referenceLocalNow: ref,
      );
      final withGrace = computeTripDeadlineUtc(
        expectedTime: '17:00',
        gracePeriodMinutes: 30,
        referenceLocalNow: ref,
      );
      expect(base, isNotNull);
      expect(withGrace, isNotNull);
      expect(base!.isUtc, isTrue);
      expect(withGrace!.difference(base), const Duration(minutes: 30));
      expect(
        computeTripDeadlineUtc(
          expectedTime: null,
          gracePeriodMinutes: 30,
          referenceLocalNow: ref,
        ),
        isNull,
      );
    });

    test('UserTrip.fromJson mem-parsing deadline_at ISO-8601', () {
      final trip = UserTrip.fromJson({
        'id': 'trip-1',
        'user_id': 'user-1',
        'title': 'Pulang',
        'destination_label': 'Rumah',
        'destination_lat': -6.2,
        'destination_lng': 106.8,
        'deadline_at': '2026-12-09T10:30:00Z',
      });
      expect(trip.deadlineAt?.toUtc(), DateTime.parse('2026-12-09T10:30:00Z'));
    });
  });

  group('SG-10: appendPendingSosPayload antrean multi-slot', () {
    test('menambahkan payload baru tanpa menimpa antrean sebelumnya hingga kapasitas maksimal', () {
      var q = <String>[];
      for (var i = 1; i <= 6; i++) {
        q = appendPendingSosPayload(q, 'entry-$i', maxEntries: 5);
      }
      expect(q, ['entry-2', 'entry-3', 'entry-4', 'entry-5', 'entry-6']);
    });
  });

  group('SG-04: Gerbang izin mic berbasis guardian aktif', () {
    Guardian buildGuardian({
      required String status,
      required bool mic,
      DateTime? expiresAt,
    }) {
      return Guardian(
        id: 'rel-$status-$mic',
        ownerId: 'owner-1',
        guardianId: 'guardian-$status-$mic',
        name: 'Guardian',
        email: 'g@example.com',
        permissions: {'gps': true, 'mic': mic, 'video': false},
        storageOption: 'stream_only',
        status: status,
        expiresAt: expiresAt,
        createdAt: DateTime.utc(2026, 12, 1),
        updatedAt: DateTime.utc(2026, 12, 1),
      );
    }

    test('mengembalikan false bila daftar kosong, hanya pending/expired, atau tanpa izin mic', () {
      expect(hasAnyActiveGuardianWithMicPermission(const [], now: fixedNow), isFalse);
      expect(
        hasAnyActiveGuardianWithMicPermission(
          [
            buildGuardian(status: 'active', mic: false),
            buildGuardian(
              status: 'active',
              mic: true,
              expiresAt: DateTime.utc(2026, 12, 9, 11, 0, 0),
            ),
            buildGuardian(status: 'pending', mic: true),
          ],
          now: fixedNow,
        ),
        isFalse,
      );
    });

    test('mengembalikan true bila ada minimal satu guardian aktif belum kedaluwarsa dengan mic true', () {
      expect(
        hasAnyActiveGuardianWithMicPermission(
          [
            buildGuardian(status: 'active', mic: false),
            buildGuardian(
              status: 'active',
              mic: true,
              expiresAt: DateTime.utc(2026, 12, 9, 13, 0, 0),
            ),
          ],
          now: fixedNow,
        ),
        isTrue,
      );
    });
  });

  group('Verifikasi struktural Wave 3 (SG-01, SG-02, SG-10)', () {
    test('migrasi 138 memuat TTL SOS, retensi location_pings, evaluator trip, & pg_cron', () {
      final sql = File(
        'supabase/migrations/138_sos_ttl_and_trip_server_escalation.sql',
      ).readAsStringSync();
      expect(sql, contains("'auto_ended'"));
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.auto_end_stale_sos_sessions'));
      expect(sql, contains('lp."timestamp"'));
      expect(sql, isNot(contains('lp.created_at')));
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.cleanup_old_location_pings'));
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.evaluate_overdue_trips'));
      expect(sql, contains('ADD COLUMN IF NOT EXISTS deadline_at TIMESTAMPTZ'));
      expect(sql, contains('on_user_trips_status_push_notify'));
      expect(sql, contains('auto_end_stale_sos_sessions_job'));
      expect(sql, contains('cleanup_old_location_pings_job'));
      expect(sql, contains('evaluate_overdue_trips_job'));
    });

    test('Edge Function & push service mendukung trip_confirm dan trip_delayed', () {
      final ts = File('supabase/functions/send-push-notification/index.ts').readAsStringSync();
      final pushDart = File('lib/data/services/push_notification_service.dart').readAsStringSync();
      final tripRepo = File('lib/data/repositories/trip_repository.dart').readAsStringSync();

      expect(ts, contains('isTripUpdate'));
      expect(ts, contains('type: "trip_confirm"'));
      expect(ts, contains('type: "trip_delayed"'));
      expect(ts, contains('expires_at.is.null,expires_at.gt.\${nowIso}'));
      expect(pushDart, contains('_handleTripPush('));
      expect(pushDart, contains("type == 'trip_delayed'"));
      expect(tripRepo, contains('computeTripDeadlineUtc('));
      expect(tripRepo, contains("'deadline_at'"));
    });

    test('Android JobScheduler & klien UI Wave 3 terpasang lengkap', () {
      final gradle = File('android/app/build.gradle.kts').readAsStringSync();
      final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      final jobService = File('android/app/src/main/kotlin/com/mekaar/mekaar_chat/SosOfflineFlushJobService.kt').readAsStringSync();
      final mainActivity = File('android/app/src/main/kotlin/com/mekaar/mekaar_chat/MainActivity.kt').readAsStringSync();
      final sosProvider = File('lib/features/sos/providers/sos_provider.dart').readAsStringSync();
      final sosActiveScreen = File('lib/features/sos/screens/sos_active_screen.dart').readAsStringSync();
      final sosViewerScreen = File('lib/features/guardian/screens/sos_viewer_screen.dart').readAsStringSync();

      expect(gradle, isNot(contains('androidx.work:work-runtime-ktx')));
      expect(manifest, contains('com.mekaar.mekaar_chat.SosOfflineFlushJobService'));
      expect(manifest, contains('android.permission.BIND_JOB_SERVICE'));
      expect(jobService, contains('JobService'));
      expect(jobService, contains('JobScheduler'));
      expect(jobService, contains('NETWORK_TYPE_ANY'));
      expect(jobService, contains('flutter.pending_sos_queue'));
      expect(jobService, contains('AndroidKeyStore'));
      expect(jobService, contains('AES/GCM/NoPadding'));
      expect(jobService, contains('/rest/v1/rpc/start_sos'));
      expect(jobService, contains('/auth/v1/token?grant_type=refresh_token'));
      expect(jobService, contains('jobFinished(params, needsReschedule)'));
      expect(mainActivity, contains('SosOfflineFlushJobService.schedule('));
      expect(mainActivity, contains('SosOfflineFlushJobService.cancel('));
      expect(sosProvider, contains('scheduleSosOfflineFlush'));
      expect(sosProvider, contains('confirmResumeActiveSOS'));
      expect(sosProvider, contains('hasAnyActiveGuardianWithMicPermission'));
      expect(sosActiveScreen, contains('Lanjutkan SOS'));
      expect(sosActiveScreen, contains('hasAnyActiveGuardianWithMicPermission('));
      expect(sosViewerScreen, contains('formatStaleLocationWarning(_updatedAt)'));
    });
  });
}
