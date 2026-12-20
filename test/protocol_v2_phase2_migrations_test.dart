import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Protokol v2 Fase 2 — Kontrak Keamanan Migrasi & Push Webhook', () {
    String read(String relativePath) =>
        File(relativePath).readAsStringSync();

    test('Migrasi 166: prekey bundle, RLS ketat, SKIP LOCKED, rate limit 10/10m',
        () {
      final sql = read(
        'supabase/migrations/166_protocol_v2_prekey_bundles_and_rate_limit.sql',
      );
      expect(sql, contains('public.v2_identity_bundles'));
      expect(sql, contains('public.v2_one_time_prekeys'));
      expect(sql, contains('public.v2_prekey_claim_rate_limits'));
      expect(
        'ENABLE ROW LEVEL SECURITY'.allMatches(sql).length,
        greaterThanOrEqualTo(3),
      );
      expect(sql, contains('REVOKE ALL ON TABLE public.v2_one_time_prekeys'));
      expect(
        sql,
        contains('REVOKE ALL ON TABLE public.v2_prekey_claim_rate_limits'),
      );
      expect(sql, contains('FOR UPDATE SKIP LOCKED'));
      expect(sql, contains("INTERVAL '10 minutes'"));
      expect(sql, contains('v_rl.claim_count >= 10'));
      expect(sql, contains('Rollback bundle_serial ditolak'));
      expect(sql, contains('SET search_path = public, auth, pg_temp'));
      expect(sql, contains('REVOKE ALL ON FUNCTION public.claim_v2_prekey_bundle'));
      expect(sql, contains('REVOKE ALL ON FUNCTION public.publish_v2_prekey_bundle'));
      expect(sql, contains('REVOKE ALL ON FUNCTION public.get_my_v2_prekey_counts'));
    });

    test('Migrasi 167: single-active-device epoch & kompatibilitas register_device',
        () {
      final sql = read(
        'supabase/migrations/167_protocol_v2_single_device_epoch.sql',
      );
      expect(sql, contains('ADD COLUMN IF NOT EXISTS device_epoch BIGINT'));
      expect(sql, contains('ADD COLUMN IF NOT EXISTS is_active BOOLEAN'));
      expect(sql, contains('ADD COLUMN IF NOT EXISTS revoked_at TIMESTAMPTZ'));
      expect(sql, contains('ADD COLUMN IF NOT EXISTS active_device_id TEXT'));
      expect(
        sql,
        contains('ADD COLUMN IF NOT EXISTS active_device_epoch BIGINT'),
      );
      expect(sql, contains('public.assert_active_v2_device'));
      expect(sql, contains('public.register_device_v2'));
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.register_device('));
      expect(sql, contains('RETURNS UUID'));
      expect(
        sql,
        contains('PERFORM public.assert_active_v2_device(v_user_id, p_device_id, p_device_epoch);'),
      );
    });

    test('Migrasi 168: group_epoch, is_control_event, & trigger anti-downgrade v2',
        () {
      final sql = read(
        'supabase/migrations/168_protocol_v2_room_encryption_and_group_epoch.sql',
      );
      expect(sql, contains('ADD COLUMN IF NOT EXISTS group_epoch BIGINT'));
      expect(
        sql,
        contains('ADD COLUMN IF NOT EXISTS encryption_version SMALLINT'),
      );
      expect(
        sql,
        contains('ADD COLUMN IF NOT EXISTS is_control_event BOOLEAN'),
      );
      expect(sql, contains('public.enforce_room_encryption_v2()'));
      expect(sql, contains('Downgrade encryption_version ditolak'));
      expect(sql, contains('IF v_room_enc_ver >= 2 THEN'));
      expect(sql, contains('public.upgrade_room_encryption_v2(p_room_id UUID)'));
      expect(sql, contains('public.bump_group_epoch(p_room_id UUID)'));
      expect(
        sql,
        contains(
          'REVOKE ALL ON FUNCTION public.enforce_room_encryption_v2() FROM PUBLIC, anon, authenticated;',
        ),
      );
    });

    test('Migrasi 169: get_user_inbox memfilter is_control_event & menjaga guard auth',
        () {
      final sql = read(
        'supabase/migrations/169_protocol_v2_inbox_and_push_control_filter.sql',
      );
      expect(sql, contains("IF v_user_id IS NULL THEN"));
      expect(
        'COALESCE(m.is_control_event, FALSE) = FALSE'.allMatches(sql).length,
        2,
      );
      expect(sql, contains("'groupEpoch', mr.group_epoch"));
      expect(sql, contains("'encryptionVersion', lm.encryption_version"));
      expect(sql, contains('REVOKE EXECUTE ON FUNCTION public.get_user_inbox() FROM PUBLIC;'));
    });

    test('Edge function push melewati is_control_event & perangkat revoked', () {
      final ts = read('supabase/functions/send-push-notification/index.ts');
      expect(ts, contains('is_control_event?: boolean;'));
      expect(ts, contains('msg.is_control_event === true'));
      expect(ts, contains('.eq("is_active", true)'));
    });
  });
}
