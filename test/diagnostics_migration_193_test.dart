import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Migrasi 193 — Log Diagnostik Opt-In (Server)', () {
    late String sql193;

    setUpAll(() {
      sql193 = File(
        'supabase/migrations/193_opt_in_diagnostics_reports_and_cron.sql',
      ).readAsStringSync();
    });

    test('tabel laporan bebas identitas, bebas created_at presisi, dan memakai UUID acak', () {
      for (final tableName in const [
        'public.call_diagnostics_reports',
        'public.chat_diagnostics_reports',
      ]) {
        final start = sql193.indexOf('CREATE TABLE IF NOT EXISTS $tableName');
        expect(start, greaterThanOrEqualTo(0), reason: tableName);
        final end = sql193.indexOf(');', start);
        final ddl = sql193.substring(start, end);

        expect(ddl, contains('id UUID PRIMARY KEY DEFAULT gen_random_uuid()'));
        expect(ddl, contains('report_day DATE NOT NULL DEFAULT CURRENT_DATE'));
        expect(ddl.contains('created_at'), isFalse, reason: tableName);
        expect(ddl.contains('BIGSERIAL'), isFalse, reason: tableName);
        expect(ddl.contains('user_id'), isFalse, reason: tableName);
        expect(ddl.contains('room_id'), isFalse, reason: tableName);
        expect(ddl.contains('message_id'), isFalse, reason: tableName);
        expect(ddl.contains('username'), isFalse, reason: tableName);
      }
    });

    test('allowlist ketat, RLS terkunci, retensi 30 hari, dan tanpa kategori ketiga', () {
      expect(sql193, contains('SECURITY DEFINER'));
      expect(sql193, contains('jsonb_object_keys(p_payload)'));
      expect(sql193, contains('REVOKE ALL ON FUNCTION public.submit_call_diagnostic(JSONB) FROM PUBLIC, anon;'));
      expect(sql193, contains('REVOKE ALL ON FUNCTION public.submit_chat_diagnostic(JSONB) FROM PUBLIC, anon;'));
      expect(sql193, contains('purge_expired_diagnostic_reports_job'));
      expect(sql193, contains('v_daily_call_diagnostics'));
      expect(sql193, contains('v_daily_chat_diagnostics'));
      expect(sql193.contains('sos_diagnostics'), isFalse);
      expect(sql193.contains('trip_diagnostics'), isFalse);
    });
  });
}
