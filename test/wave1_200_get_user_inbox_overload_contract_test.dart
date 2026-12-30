import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';

void main() {
  group('Wave 1 — Migrasi 200 & Probe 200 (Overload get_user_inbox & Audit anon)', () {
    final migFile = File(
      'supabase/migrations/200_drop_legacy_get_user_inbox_uuid_overload.sql',
    );
    final probeFile = File('supabase/probes/probe_wave1_200.sql');
    final chatRepoFile = File('lib/data/repositories/chat_repository.dart');

    test('get_user_inbox_uuid_anon_idor', () {
      expect(migFile.existsSync(), isTrue);
      final sql = migFile.readAsStringSync();

      // Header menyebut overload yatim di luar riwayat migrasi, DROP manual sudah berhasil, & idempoten
      expect(sql, contains('yatim'));
      expect(sql, contains('dari luar riwayat migrasi'));
      expect(sql, contains('manual'));
      expect(sql, contains('idempoten'));

      // DROP idempoten tanpa CASCADE
      expect(sql, contains('BEGIN;'));
      expect(sql, contains('COMMIT;'));
      expect(sql, contains('DROP FUNCTION IF EXISTS public.get_user_inbox(UUID);'));
      expect(RegExp(r'\bCASCADE\b', caseSensitive: false).hasMatch(sql), isFalse);

      // Blok audit RAISE EXCEPTION bila masih ada selain tepat 1 nol-argumen
      expect(sql, contains('IF v_count <> 1 OR v_zero_arg_count <> 1 THEN'));
      expect(sql, contains('RAISE EXCEPTION'));
      expect(sql, contains("pg_get_function_identity_arguments(p.oid) = ''"));

      // Penegasan ulang ACL public.get_user_inbox() tanpa mencabut service_role
      expect(
        sql,
        contains('REVOKE ALL ON FUNCTION public.get_user_inbox() FROM PUBLIC, anon;'),
      );
      expect(
        sql,
        contains('GRANT EXECUTE ON FUNCTION public.get_user_inbox() TO authenticated;'),
      );
      expect(
        RegExp(
          r'REVOKE\s+ALL\s+ON\s+FUNCTION\s+public\.get_user_inbox\(\)\s+FROM\s+[^;]*service_role',
          caseSensitive: false,
        ).hasMatch(sql),
        isFalse,
      );

      // Pencabutan 6 fungsi trigger SECURITY DEFINER dari PUBLIC, anon, authenticated
      for (final trigSig in const [
        'public.guard_announcement_mode_messages()',
        'public.guard_permanent_username()',
        'public.guard_trip_permissions_update()',
        'public.guard_tombstoned_username()',
        'public.clear_pinned_message_on_delete()',
        'public.guard_username_format()',
      ]) {
        expect(sql, contains("'$trigSig'"));
      }
      expect(
        sql,
        contains('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated'),
      );

      // Pencabutan PUBLIC dari get_server_time() sambil mempertahankan anon & authenticated
      expect(
        sql,
        contains('REVOKE ALL ON FUNCTION public.get_server_time() FROM PUBLIC;'),
      );
      expect(
        sql,
        contains(
          'GRANT EXECUTE ON FUNCTION public.get_server_time() TO anon, authenticated;',
        ),
      );
      expect(
        RegExp(
          r'REVOKE\s+[^;]*get_server_time\(\)\s+FROM\s+[^;]*\banon\b',
          caseSensitive: false,
        ).hasMatch(sql),
        isFalse,
      );
    });

    test('get_user_inbox_nol_argumen_ambigu_42725', () {
      final migDir = Directory('supabase/migrations');
      final migFiles = migDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.sql'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      expect(migFiles, isNotEmpty);

      final createRe = RegExp(
        r'CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:public\.)?get_user_inbox\s*\(([^)]*)\)',
        caseSensitive: false,
      );
      final withArgRe = RegExp(r'get_user_inbox\s*\(([^)]+)\)', caseSensitive: false);

      final argHits = <String>[];
      for (final f in migFiles) {
        final name = f.uri.pathSegments.last;
        final content = f.readAsStringSync();

        for (final m in createRe.allMatches(content)) {
          expect(
            m.group(1)!.trim(),
            isEmpty,
            reason: '$name mendefinisikan get_user_inbox berargumen: ${m.group(0)}',
          );
        }

        for (final m in withArgRe.allMatches(content)) {
          argHits.add('$name: ${m.group(0)}');
        }
      }

      // Satu-satunya kemunculan get_user_inbox(...) berargumen di seluruh supabase/migrations/
      // wajib tepat baris DROP di migrasi 200.
      expect(
        argHits,
        equals(['200_drop_legacy_get_user_inbox_uuid_overload.sql: get_user_inbox(UUID)']),
      );

      // Klien hanya memanggil RPC nol-argumen
      final repoSrc = chatRepoFile.readAsStringSync();
      expect(repoSrc, contains(".rpc('get_user_inbox')"));
      expect(
        RegExp(r"\.rpc\(\s*'get_user_inbox'\s*,").hasMatch(repoSrc),
        isFalse,
      );

      // Flag Protokol v2 tetap mati
      expect(kEnableProtocolV2, isFalse);
    });

    test('secdef_anon_di_luar_allowlist', () {
      expect(probeFile.existsSync(), isTrue);
      final probe = probeFile.readAsStringSync();
      final migSql = migFile.readAsStringSync();

      // Header prasyarat & hasil, transaksi rollback-safe
      expect(probe, contains('Prasyarat:'));
      expect(probe, contains('Hasil yang diharapkan:'));
      expect(probe, contains('BEGIN;'));
      expect(probe, contains('ROLLBACK;'));
      expect(probe, contains('ON COMMIT DROP'));

      // Seluruh 7 skenario wajib
      for (final scenario in const [
        '01_get_user_inbox_single_zero_arg_overload',
        '02_get_user_inbox_privileges_anon_auth_service_role',
        '03_get_user_inbox_uuid_anon_idor',
        '04_get_user_inbox_nol_argumen_ambigu_42725',
        '05_migration_200_idempotency_clean_and_orphan_states',
        '06_trigger_secdef_and_get_server_time_grants',
        '07_secdef_anon_di_luar_allowlist',
      ]) {
        expect(probe, contains("'$scenario'"));
      }

      // Matriks 4 aktor pada panggilan 1-argumen (42883) dan 0-argumen
      expect(probe, contains("v_uuid_anon_code = '42883'"));
      expect(probe, contains("v_uuid_owner_code = '42883'"));
      expect(probe, contains("v_uuid_other_code = '42883'"));
      expect(probe, contains("v_uuid_srv_code = '42883'"));
      expect(probe, contains("v_zero_anon_code = '42501'"));
      expect(probe, contains("v_zero_srv_code = '42501'"));
      expect(probe, contains('v_room_owner::text'));
      expect(probe, contains('v_room_other::text'));

      // Interleaving idempotensi keadaan bersih dan overload yatim
      expect(probe, contains('v_idem_clean_cnt = 1'));
      expect(probe, contains('v_idem_with_orphan_cnt = 2'));
      expect(probe, contains('v_idem_after_first_drop_cnt = 1'));
      expect(probe, contains('v_idem_after_second_drop_cnt = 1'));
      expect(probe, contains("EXECUTE 'SELECT public.get_user_inbox()' INTO v_res;"));

      // Audit kelas celah SECURITY DEFINER + anon TANPA pengecualian trigger
      expect(probe, contains('p.prosecdef = TRUE'));
      expect(probe, contains("has_function_privilege('anon', p.oid, 'EXECUTE')"));
      expect(probe, contains('oidvectortypes(p.proargtypes)'));
      expect(probe, isNot(contains("prorettype <> 'trigger'")));
      expect(probe, isNot(contains("prorettype != 'trigger'")));
      expect(probe, contains('07_secdef_anon_allowlist_'));
      expect(probe, contains('07_secdef_anon_fail_'));

      // Allowlist tepat 3 fungsi repo (tanpa resolve_login_email maupun get_user_inbox)
      final allowStart = probe.indexOf('v_allowlist_sigs TEXT[] := ARRAY[');
      final allowEnd = probe.indexOf('];', allowStart);
      final allowBlock = probe.substring(allowStart, allowEnd);
      for (final allowed in const [
        'public.get_app_update_policy()',
        'public.get_server_time()',
        'public.is_username_available(text)',
      ]) {
        expect(allowBlock, contains("'$allowed'"));
      }
      expect(allowBlock, isNot(contains('resolve_login_email')));
      expect(allowBlock, isNot(contains('get_user_inbox')));

      // Nol specifier printf non-PostgreSQL di seluruh literal format(...)
      final formatCallRe = RegExp(r"format\('((?:[^']|'')*)'");
      final badSpecRe = RegExp(r'%\.[0-9]+[a-zA-Z]|%[dfgux]');
      for (final entry in {'probe_wave1_200.sql': probe, 'migration_200': migSql}.entries) {
        final matches = formatCallRe.allMatches(entry.value).toList();
        expect(matches, isNotEmpty, reason: '${entry.key} harus memiliki format()');
        for (final m in matches) {
          final fmtLiteral = m.group(1) ?? '';
          expect(
            badSpecRe.hasMatch(fmtLiteral),
            isFalse,
            reason: 'Specifier non-PostgreSQL ditemukan di ${entry.key}: $fmtLiteral',
          );
        }
      }

      // Setiap RESET ROLE; wajib langsung diikuti reset request.jwt.claims ke '{}'
      final lines = probe.split('\n');
      var resetRoleCount = 0;
      for (var i = 0; i < lines.length; i++) {
        if (lines[i].trim() == 'RESET ROLE;') {
          resetRoleCount++;
          expect(
            i + 1 < lines.length &&
                lines[i + 1].trim() ==
                    "PERFORM set_config('request.jwt.claims', '{}', TRUE);",
            isTrue,
            reason: 'RESET ROLE; baris ${i + 1} wajib membersihkan request.jwt.claims',
          );
        }
      }
      final allClearJwtCount = RegExp(
        r"PERFORM set_config\('request\.jwt\.claims', '\{\}', TRUE\);",
      ).allMatches(probe).length;
      expect(resetRoleCount, greaterThan(0));
      expect(allClearJwtCount, resetRoleCount);
    });
  });
}
