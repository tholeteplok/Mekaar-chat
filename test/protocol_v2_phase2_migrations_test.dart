import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Protokol v2 Fase 2 — Kontrak Keamanan Migrasi & Push Webhook', () {
    String read(String relativePath) =>
        File(relativePath).readAsStringSync();

    test('Migrasi 172: prekey bundle, RLS ketat, SKIP LOCKED, rate limit 10/10m',
        () {
      final sql = read(
        'supabase/migrations/172_protocol_v2_prekey_bundles_and_rate_limit.sql',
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
      expect(sql, contains('Rollback bundle ditolak'));
      expect(sql, contains('SET search_path = public, auth, pg_temp'));
      expect(sql, contains('REVOKE ALL ON FUNCTION public.claim_v2_prekey_bundle'));
      expect(sql, contains('REVOKE ALL ON FUNCTION public.publish_v2_prekey_bundle'));
      expect(sql, contains('REVOKE ALL ON FUNCTION public.get_my_v2_prekey_counts'));
    });

    test('Migrasi 173: single-active-device epoch & kompatibilitas register_device',
        () {
      final sql = read(
        'supabase/migrations/173_protocol_v2_single_device_epoch.sql',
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

    test('Migrasi 174: group_epoch, is_control_event, & trigger anti-downgrade v2',
        () {
      final sql = read(
        'supabase/migrations/174_protocol_v2_room_encryption_and_group_epoch.sql',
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

    test('Migrasi 175: get_user_inbox memfilter is_control_event & menjaga guard auth',
        () {
      final sql = read(
        'supabase/migrations/175_protocol_v2_inbox_and_push_control_filter.sql',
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

    test('Migrasi 196 (F-10): bentuk pesan, tombstone & klasifikasi immutable',
        () {
      final sql = read(
        'supabase/migrations/196_f10_message_shape_and_immutable_classification.sql',
      );
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.enforce_room_encryption_v2()'));
      expect(sql, contains('SECURITY DEFINER'));
      expect(sql, contains('SET search_path = public, pg_temp'));
      expect(sql, contains("COALESCE(auth.role(), '') = 'service_role'"));
      expect(sql, contains("session_user IN ('postgres', 'supabase_admin')"));
      expect(sql, contains('IF v_room_type IS NULL THEN'));
      expect(sql, contains("v_is_control AND (v_msg_type <> 'system' OR NOT v_is_encrypted)"));
      expect(sql, contains("v_msg_type = 'system' AND NOT v_is_encrypted"));
      expect(sql, contains('v_room_enc_ver < 2 AND v_msg_enc_ver >= 2'));
      expect(sql, contains('BEFORE INSERT OR UPDATE OF'));
      expect(
        sql,
        contains(
          'REVOKE ALL ON FUNCTION public.enforce_room_encryption_v2() FROM PUBLIC, anon, authenticated;',
        ),
      );

      expect(
        sql,
        contains(
          'CREATE OR REPLACE FUNCTION public.guard_messages_classification_immutable()',
        ),
      );
      expect(sql, contains('SECURITY INVOKER'));
      expect(sql, contains("IF current_user IN ('authenticated', 'anon') THEN"));
      for (final col in const [
        'room_id',
        'sender_id',
        'msg_type',
        'is_encrypted',
        'encryption_version',
        'is_control_event',
        'created_at',
      ]) {
        expect(sql, contains('NEW.$col IS DISTINCT FROM OLD.$col'));
      }
      expect(
        sql,
        contains(
          'REVOKE ALL ON FUNCTION public.guard_messages_classification_immutable() FROM PUBLIC, anon, authenticated;',
        ),
      );
      // Tidak boleh ada backfill UPDATE public.messages dalam migrasi 196
      expect(sql, isNot(contains('UPDATE public.messages')));
    });

    test('Probe 196 & keunikan nomor migrasi', () {
      final probe = read('supabase/probes/probe_f10_message_shape_196.sql');
      expect(probe, contains('BEGIN;'));
      expect(probe, contains('ROLLBACK;'));
      for (final scenario in const [
        '01_prasyarat_fungsi_trigger_dan_grant',
        '02_kontrol_positif_skdm_grup_v1_dan_room_v2',
        '03_system_plaintext_ditolak_di_normal_grup_v1_dan_v2',
        '04_is_control_event_pada_text_atau_plaintext_ditolak',
        '05_plaintext_grup_v1_dan_downgrade_room_v2_ditolak',
        '06_encryption_version_2_di_room_non_v2_ditolak',
        '07_tombstone_bercontent_ditolak_dan_kosong_diterima',
        '08_room_tidak_ditemukan_ditolak_bukan_fail_open',
        '09_update_authenticated_ubah_klasifikasi_ditolak_7_kolom',
        '10_update_sah_edit_reaksi_scrub_dan_guardian_soft_delete_diterima',
        '11_legal_hold_tetap_memblokir_mutasi_bukti',
      ]) {
        expect(probe, contains(scenario));
      }

      final dir = Directory('supabase/migrations');
      final numbers = <String, String>{};
      for (final entry in dir.listSync().whereType<File>()) {
        final name = entry.uri.pathSegments.last;
        if (!name.endsWith('.sql')) continue;
        final prefix = name.split('_').first;
        expect(
          numbers.containsKey(prefix),
          isFalse,
          reason: 'Nomor migrasi ganda $prefix: ${numbers[prefix]} vs $name',
        );
        numbers[prefix] = name;
      }
    });
  });
}
