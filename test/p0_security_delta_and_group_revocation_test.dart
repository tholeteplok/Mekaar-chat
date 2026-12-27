import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('P0 Delta RLS, Revokasi Grup (KG-01), & Edge Function (EF-03)', () {
    test(
      'definisi terbaru public.is_room_participant selalu menyaring deleted_at IS NULL',
      () {
        final migrationsDir = Directory('supabase/migrations');
        expect(migrationsDir.existsSync(), isTrue);

        final sqlFiles = migrationsDir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.toLowerCase().endsWith('.sql'))
            .toList()
          ..sort((a, b) {
            int prefixOf(File f) {
              final name = f.uri.pathSegments.last;
              final match = RegExp(r'^(\d+)_').firstMatch(name);
              return match != null ? int.parse(match.group(1)!) : -1;
            }

            return prefixOf(a).compareTo(prefixOf(b));
          });

        File? latestFileDefiningIsRoomParticipant;
        String? latestFnBody;
        for (final file in sqlFiles) {
          final content = file.readAsStringSync();
          final fnMatch = RegExp(
            r'CREATE\s+OR\s+REPLACE\s+FUNCTION\s+public\.is_room_participant\b[\s\S]*?\$\$;',
            caseSensitive: false,
          ).firstMatch(content);
          if (fnMatch != null) {
            latestFileDefiningIsRoomParticipant = file;
            latestFnBody = fnMatch.group(0);
          }
        }

        expect(latestFileDefiningIsRoomParticipant, isNotNull);
        expect(
          latestFileDefiningIsRoomParticipant!.uri.pathSegments.last,
          startsWith('140_'),
        );
        expect(latestFnBody, contains('AND rp.deleted_at IS NULL'));
        expect(
          latestFileDefiningIsRoomParticipant.readAsStringSync(),
          contains(
            'REVOKE ALL ON FUNCTION public.is_room_participant(uuid, uuid) FROM PUBLIC, anon',
          ),
        );
      },
    );

    test(
      'migrasi 140 menutup DR-01, DR-02, DR-03, dan Blind Spot #1/#2/#3',
      () {
        final sql = File(
          'supabase/migrations/140_p0_security_delta_and_group_revocation.sql',
        ).readAsStringSync();

        // DR-01: pencabutan hak execute anon & authenticated pada 3 fungsi cron 138
        expect(
          sql,
          contains(
            'REVOKE ALL ON FUNCTION public.auto_end_stale_sos_sessions(integer, integer) FROM PUBLIC, anon, authenticated',
          ),
        );
        expect(
          sql,
          contains(
            'REVOKE ALL ON FUNCTION public.cleanup_old_location_pings(integer) FROM PUBLIC, anon, authenticated',
          ),
        );
        expect(
          sql,
          contains(
            'REVOKE ALL ON FUNCTION public.evaluate_overdue_trips(integer) FROM PUBLIC, anon, authenticated',
          ),
        );

        // Blind Spot #1: handle_new_message_restore_rooms mengecualikan grup
        final restoreMatch = RegExp(
          r'CREATE\s+OR\s+REPLACE\s+FUNCTION\s+public\.handle_new_message_restore_rooms\b[\s\S]*?\$\$;',
          caseSensitive: false,
        ).firstMatch(sql);
        expect(restoreMatch, isNotNull);
        expect(restoreMatch!.group(0), contains("room_type <> 'group'"));

        // Blind Spot #2: guard_room_participants_role_escalation memblokir self-resurrection
        final guardRpMatch = RegExp(
          r'CREATE\s+OR\s+REPLACE\s+FUNCTION\s+public\.guard_room_participants_role_escalation\b[\s\S]*?\$\$;',
          caseSensitive: false,
        ).firstMatch(sql);
        expect(guardRpMatch, isNotNull);
        expect(
          guardRpMatch!.group(0),
          contains('OLD.deleted_at IS NOT NULL AND NEW.deleted_at IS NULL'),
        );
        expect(guardRpMatch.group(0), contains("room_type = 'group'"));

        // DR-02: guard_guardians_direct_update menggunakan SECURITY INVOKER (bukan DEFINER)
        final guardGuardiansMatch = RegExp(
          r'CREATE\s+OR\s+REPLACE\s+FUNCTION\s+public\.guard_guardians_direct_update\b[\s\S]*?\$\$;',
          caseSensitive: false,
        ).firstMatch(sql);
        expect(guardGuardiansMatch, isNotNull);
        expect(guardGuardiansMatch!.group(0), contains('SECURITY INVOKER'));
        expect(
          guardGuardiansMatch.group(0),
          isNot(contains('SECURITY DEFINER')),
        );

        // DR-03: search_path eksplisit pada enforce_immutable_sos_public_key()
        expect(
          sql,
          contains(
            'ALTER FUNCTION public.enforce_immutable_sos_public_key() SET search_path = public, pg_temp',
          ),
        );

        // Blind Spot #3: keempat RPC proteksi room migrasi 108 menyaring deleted_at IS NULL
        for (final fn in [
          'set_room_screenshot_protection',
          'get_room_screenshot_protection',
          'set_room_forwarding_protection',
          'get_room_forwarding_protection',
        ]) {
          final rpcMatch = RegExp(
            'CREATE\\s+OR\\s+REPLACE\\s+FUNCTION\\s+public\\.$fn\\b[\\s\\S]*?\\\$\\\$;',
            caseSensitive: false,
          ).firstMatch(sql);
          expect(rpcMatch, isNotNull, reason: 'RPC $fn harus ada di migrasi 140');
          expect(
            rpcMatch!.group(0),
            contains('deleted_at IS NULL'),
            reason: 'RPC $fn wajib menyaring deleted_at IS NULL',
          );
        }
      },
    );

    test(
      'EF-03: send-push-notification menyaring deleted_at null pada fan-out pesan',
      () {
        final ts = File(
          'supabase/functions/send-push-notification/index.ts',
        ).readAsStringSync();

        final branchStart = ts.indexOf('if (payload.table === "messages")');
        expect(branchStart, greaterThanOrEqualTo(0));
        final nextSection = ts.indexOf('const messaging = getMessaging', branchStart);
        expect(nextSection, greaterThan(branchStart));
        final fanoutBlock = ts.substring(branchStart, nextSection);

        expect(fanoutBlock, contains('.from("room_participants")'));
        expect(fanoutBlock, contains('.is("deleted_at", null)'));
      },
    );

    test(
      'definisi terbaru guard_room_participants_role_escalation tidak memakai bypass current_user = postgres',
      () {
        final migrationsDir = Directory('supabase/migrations');
        final sqlFiles = migrationsDir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.toLowerCase().endsWith('.sql'))
            .toList()
          ..sort((a, b) {
            int prefixOf(File f) {
              final name = f.uri.pathSegments.last;
              final match = RegExp(r'^(\d+)_').firstMatch(name);
              return match != null ? int.parse(match.group(1)!) : -1;
            }

            return prefixOf(a).compareTo(prefixOf(b));
          });

        File? latestFile;
        String? latestFnBody;
        for (final file in sqlFiles) {
          final content = file.readAsStringSync();
          final fnMatch = RegExp(
            r'CREATE\s+OR\s+REPLACE\s+FUNCTION\s+public\.guard_room_participants_role_escalation\b[\s\S]*?\$\$;',
            caseSensitive: false,
          ).firstMatch(content);
          if (fnMatch != null) {
            latestFile = file;
            latestFnBody = fnMatch.group(0);
          }
        }

        expect(latestFile, isNotNull);
        final latestNum = int.parse(
          latestFile!.uri.pathSegments.last.split('_').first,
        );
        expect(latestNum, greaterThanOrEqualTo(142));
        expect(
          latestFnBody,
          contains("COALESCE(v_role, '') = 'service_role' OR auth.uid() IS NULL"),
        );
        expect(latestFnBody, isNot(contains("current_user = 'postgres'")));
        expect(
          latestFnBody,
          contains('OLD.deleted_at IS NOT NULL AND NEW.deleted_at IS NULL'),
        );
        expect(latestFnBody, contains("room_type = 'group'"));
      },
    );
  });
}
