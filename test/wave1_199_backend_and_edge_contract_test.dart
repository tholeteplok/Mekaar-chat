import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Wave 1 — Migrasi 199, Probe 199, & Kontrak Edge Functions', () {
    final migFile = File(
      'supabase/migrations/199_wave1_calls_devices_v2_rpcs_edge_rl_and_perf.sql',
    );
    final probeFile = File('supabase/probes/probe_wave1_199.sql');
    final pushFile = File('supabase/functions/send-push-notification/index.ts');
    final turnFile = File('supabase/functions/turn-credentials/index.ts');

    test('calls_matriks_peran_dan_pompa_duration_pasca_terminal', () {
      expect(migFile.existsSync(), isTrue);
      final sql = migFile.readAsStringSync();

      // Immutabilitas 6 kolom identitas & trigger lama dikonsolidasikan
      expect(
        sql,
        contains('DROP TRIGGER IF EXISTS trg_check_call_update_immutability ON public.calls;'),
      );
      expect(sql, contains('NEW.caller_id IS DISTINCT FROM OLD.caller_id'));
      expect(sql, contains('NEW.receiver_id IS DISTINCT FROM OLD.receiver_id'));
      expect(sql, contains('NEW.room_id IS DISTINCT FROM OLD.room_id'));
      expect(sql, contains('NEW.call_type IS DISTINCT FROM OLD.call_type'));
      expect(sql, contains('NEW.created_at IS DISTINCT FROM OLD.created_at'));

      // Post-terminal freeze harus berada SEBELUM matriks peran & kalkulasi durasi
      final freezeIdx = sql.indexOf("IF OLD.status IN ('declined', 'busy', 'missed', 'ended', 'failed')");
      final roleIdx = sql.indexOf("AND NEW.status IN ('answered', 'declined', 'busy', 'ringing')");
      final durIdx = sql.indexOf('FLOOR(EXTRACT(EPOCH FROM (NEW.ended_at - NEW.started_at)))');
      expect(freezeIdx, greaterThan(0));
      expect(roleIdx, greaterThan(freezeIdx));
      expect(durIdx, greaterThan(freezeIdx));

      // Clamp jam server +5 detik & hide_all_room_calls deleted_at IS NULL
      expect(sql, contains("INTERVAL '5 seconds'"));
      expect(
        RegExp(
          r'CREATE OR REPLACE FUNCTION public\.hide_all_room_calls[\s\S]*?AND deleted_at IS NULL',
        ).hasMatch(sql),
        isTrue,
      );

      // RLS update tidak lagi memblokir status lawan pasca-terminal
      expect(
        RegExp(
          r'CREATE POLICY "Allow participants to update calls"[\s\S]*?public\.is_user_active\(\)',
        ).hasMatch(sql),
        isTrue,
      );
    });

    test('soft_revoke_perangkat_dan_claim_bundle_perangkat_dicabut', () {
      final sql = migFile.readAsStringSync();

      // Soft-revoke (2A): tidak hard-DELETE user_devices
      final revokeStart = sql.indexOf('CREATE OR REPLACE FUNCTION public.revoke_device');
      final listStart = sql.indexOf('CREATE OR REPLACE FUNCTION public.list_my_devices');
      final revokeSection = sql.substring(revokeStart, listStart);
      expect(revokeSection, isNot(contains('DELETE FROM public.user_devices')));
      expect(revokeSection, contains('is_active = FALSE'));
      expect(revokeSection, contains('protocol_v2_active = FALSE'));
      expect(revokeSection, contains('revoked_at ='));
      expect(revokeSection, contains('fcm_token = NULL'));
      expect(revokeSection, contains('DELETE FROM public.v2_one_time_prekeys'));

      // list_my_devices memfilter is_active = TRUE
      expect(
        RegExp(
          r'CREATE OR REPLACE FUNCTION public\.list_my_devices[\s\S]*?AND is_active = TRUE',
        ).hasMatch(sql),
        isTrue,
      );

      // assert_active_v2_device fail-closed saat active_device_id IS NULL / suspended
      expect(sql, contains('IF v_active_device_id IS NULL'));
      expect(sql, contains('IF NOT FOUND OR v_is_suspended THEN'));

      // publish_v2_prekey_bundle: FOR SHARE sebelum assert, <=100 sebelum loop, octet_length, pq_opks signature wajib
      final pubStart = sql.indexOf('CREATE OR REPLACE FUNCTION public.publish_v2_prekey_bundle');
      final claimStart = sql.indexOf('CREATE OR REPLACE FUNCTION public.claim_v2_prekey_bundle');
      final pubBody = sql.substring(pubStart, claimStart);
      expect(pubBody.indexOf('jsonb_array_length(p_olm_otks) > 100'), lessThan(pubBody.indexOf('FOR v_item IN')));
      expect(pubBody.indexOf('FOR SHARE;'), lessThan(pubBody.indexOf('PERFORM public.assert_active_v2_device')));
      expect(pubBody, contains('octet_length('));
      expect(pubBody, contains('Item pq_opks wajib memiliki key_id, public_key, dan signature non-kosong'));

      // claim_v2_prekey_bundle: tolak self-claim, target RL 30/10m, aktif+protocol_v2_active, DELETE ... RETURNING
      final claimBody = sql.substring(claimStart, sql.indexOf('CREATE OR REPLACE FUNCTION public.bump_group_epoch'));
      expect(claimBody, contains('IF p_target_profile_id = v_caller_id THEN'));
      expect(claimBody, contains('v2_prekey_claim_target_rate_limits'));
      expect(claimBody, contains('v_trl.claim_count >= 30'));
      expect(claimBody, contains('ud.is_active = TRUE'));
      expect(claimBody, contains('ud.protocol_v2_active = TRUE'));
      expect(claimBody, contains('DELETE FROM public.v2_one_time_prekeys t'));
      expect(claimBody, isNot(contains('consumed_by = v_caller_id')));
    });

    test('perbaikan_119_196_grants_anon_indeks_dan_inbox_lateral', () {
      final sql = migFile.readAsStringSync();

      // bump_group_epoch khusus owner/admin & v2+
      expect(sql, contains('IF v_enc_ver < 2 THEN'));
      expect(sql, contains("IF v_role IS NULL OR v_role NOT IN ('owner', 'admin') THEN"));

      // upgrade_group_encryption_version tanpa updated_at = NOW()
      final upgStart = sql.indexOf('CREATE OR REPLACE FUNCTION public.upgrade_group_encryption_version');
      final upgEnd = sql.indexOf(r'DO $$', upgStart);
      final upgBody = sql
          .substring(upgStart, upgEnd)
          .split('\n')
          .where((l) => !l.trimLeft().startsWith('--'))
          .join('\n');
      expect(upgBody, isNot(contains('updated_at = NOW()')));

      // Anti-resurrection & CHECK 0..2
      expect(sql, contains('CHECK (encryption_version BETWEEN 0 AND 2)'));
      expect(sql, contains('Kebangkitan tombstone pesan ditolak.'));
      expect(sql, contains('Kebangkitan tombstone pesan tidak diizinkan.'));

      // DB edge rate limit service_role-only
      expect(sql, contains('CREATE TABLE IF NOT EXISTS public.edge_rate_limits'));
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.consume_edge_rate_limit'));
      expect(
        sql,
        contains('REVOKE ALL ON FUNCTION public.consume_edge_rate_limit(TEXT, INTEGER, INTEGER) FROM PUBLIC, anon, authenticated;'),
      );

      // 7 indeks + get_user_inbox LATERAL m.is_control_event = FALSE
      for (final idx in const [
        'idx_calls_room_created_at',
        'idx_calls_receiver_status_created_at',
        'idx_calls_caller_created_at',
        'idx_messages_auto_delete_at_partial',
        'idx_messages_silent_deleted_at_partial',
        'idx_chat_rooms_scheduled_wipe_partial',
        'idx_chat_rooms_pinned_message_partial',
      ]) {
        expect(sql, contains(idx));
      }
      final inboxStart = sql.indexOf('CREATE OR REPLACE FUNCTION public.get_user_inbox()');
      final inboxBody = sql.substring(inboxStart);
      expect(inboxBody, contains('m.is_control_event = FALSE'));
      expect(inboxBody, isNot(contains('COALESCE(m.is_control_event, FALSE)')));
      expect(inboxBody, contains('LEFT JOIN LATERAL'));
      expect(inboxBody, contains('LIMIT 1'));
      expect(inboxBody, contains('REVOKE ALL ON FUNCTION'));

      // Probe rollback-safe lengkap
      final probe = probeFile.readAsStringSync();
      expect(probe, contains('BEGIN;'));
      expect(probe, contains('ROLLBACK;'));
      expect(probe, contains('PASS'));
      expect(probe, contains('FAIL'));
      expect(probe, contains('idx_messages_room_non_control_created'));
    });

    test('push_replay_basi_mute_dan_notifikasi_panggilan_masuk_tanpa_notification_android', () {
      final pushSrc = pushFile.readAsStringSync();

      // Tanpa rate limit in-memory; wajib consume_edge_rate_limit DB fail-closed
      expect(pushSrc, isNot(contains('jwtRateBuckets')));
      expect(pushSrc, contains('consume_edge_rate_limit'));

      // JWT fallback menimpa payload.record dengan baris otoritatif DB
      expect(pushSrc, contains('payload.record = existingMsg'));
      expect(pushSrc, contains('payload.record = existingCall'));

      // Cek suspended, blokir dua arah, staleness 120s/60s, silent delete, & mute panggilan
      expect(pushSrc, contains('is_silent_deleted'));
      expect(pushSrc, contains('MESSAGE_INSERT_MAX_AGE_MS = 120_000'));
      expect(pushSrc, contains('CALL_UPDATE_MAX_AGE_MS = 60_000'));
      expect(pushSrc, contains('isUserSuspended'));
      expect(pushSrc, contains('isPairBlocked'));
      expect(pushSrc, contains('receiverPart.is_muted'));

      // Android panggilan: data-only high-priority (nol top-level notification / android.notification)
      final callBlock = pushSrc.substring(pushSrc.indexOf('Handle Call INSERT / UPDATE'));
      expect(callBlock, isNot(contains('notification: {')));
      expect(callBlock, contains('priority: "high"'));
      // iOS alert hanya isIncoming || isMissed
      expect(callBlock, contains('const showIosAlert = isIncoming || isMissed;'));
      expect(callBlock, contains('aps: apnsAps'));
    });

    test('turn_credentials_ttl_4jam_403_suspended_dan_db_ratelimit', () {
      final turnSrc = turnFile.readAsStringSync();

      expect(turnSrc, contains('CLOUDFLARE_TTL_SECONDS = 14400'));
      expect(turnSrc, isNot(contains('rateBuckets')));
      expect(turnSrc, contains('consume_edge_rate_limit'));
      expect(turnSrc, contains('is_suspended === true'));
      expect(turnSrc, contains('403'));
      expect(turnSrc, contains('429'));
      expect(turnSrc, contains('503'));
    });

    test('main_dart_decline_memakai_timestamp_utc', () {
      final mainSrc = File('lib/main.dart').readAsStringSync();
      expect(
        mainSrc,
        contains("'ended_at': DateTime.now().toUtc().toIso8601String()"),
      );
      expect(
        mainSrc,
        contains("'updated_at': DateTime.now().toUtc().toIso8601String()"),
      );
    });
  });
}
