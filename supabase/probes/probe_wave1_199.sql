-- ==============================================================================
-- probe_wave1_199.sql
-- Verifikasi rollback-safe untuk migrasi
--   199_wave1_calls_devices_v2_rpcs_edge_rl_and_perf.sql
--
-- Prasyarat:
--   - Migrasi 01..199 sudah diterapkan di proyek Supabase target via Supabase CLI
--     (JANGAN jalankan sebelum migrasi 199 live).
--   - Dijalankan sebagai role pemilik/postgres pada sesi bersih (tanpa transaksi
--     terbuka lain).
--   - Edge Function send-push-notification dan turn-credentials hanya boleh
--     di-deploy SESUDAH seluruh baris probe ini berstatus PASS.
--
-- Hasil yang diharapkan:
--   - Tepat 12 baris scenario pada output akhir, seluruhnya status = 'PASS'.
--   - Seluruh mutasi di-rollback otomatis (ROLLBACK di akhir berkas).
-- ==============================================================================

BEGIN;

CREATE TEMP TABLE _probe_199_results (
  scenario TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  detail TEXT
) ON COMMIT DROP;

DO $$
DECLARE
  v_caller UUID := gen_random_uuid();
  v_recv UUID := gen_random_uuid();
  v_third UUID := gen_random_uuid();
  v_susp UUID := gen_random_uuid();
  v_unknown UUID := gen_random_uuid();

  v_room_normal UUID := gen_random_uuid();
  v_room_group_v0 UUID := gen_random_uuid();
  v_room_group_v2 UUID := gen_random_uuid();

  v_call_ins UUID;
  v_call_upd UUID := gen_random_uuid();
  v_call_id UUID := gen_random_uuid();
  v_call_race UUID := gen_random_uuid();

  v_msg_del UUID := gen_random_uuid();
  v_msg_norm UUID := gen_random_uuid();
  v_msg_ctrl UUID := gen_random_uuid();
  v_msg_hidden UUID := gen_random_uuid();
  v_msg_old_cleared UUID := gen_random_uuid();
  v_msg_grp0_vis UUID := gen_random_uuid();

  v_ins_row public.calls%ROWTYPE;
  v_ins_ok BOOLEAN := FALSE;

  v_upd_past TIMESTAMPTZ;
  v_upd_fut TIMESTAMPTZ;
  v_upd_term_orig TIMESTAMPTZ;
  v_upd_term_after TIMESTAMPTZ;
  v_now_ref TIMESTAMPTZ;
  v_upd_ok BOOLEAN := FALSE;

  v_caller_spoof_denied BOOLEAN := FALSE;
  v_immut_denied BOOLEAN := FALSE;
  v_dur_after INT := -1;
  v_status_after TEXT;
  v_race_status TEXT;
  v_hide_denied BOOLEAN := FALSE;

  v_reg_res JSONB;
  v_caller_epoch BIGINT := 1;
  v_recv_epoch BIGINT := 1;
  v_dup_soft_revoked BOOLEAN := FALSE;
  v_list_cnt INT := 0;
  v_dup_revoked INT := 0;
  v_dup_active_cnt INT := 0;
  v_revoked_active BOOLEAN;
  v_revoked_fcm TEXT;
  v_otk_left INT := -1;
  v_active_dev_after TEXT;
  v_profile_fcm_after TEXT;

  v_assert_null_denied BOOLEAN := FALSE;
  v_assert_susp_denied BOOLEAN := FALSE;
  v_pub_pq_nosig_denied BOOLEAN := FALSE;
  v_pub_over100_denied BOOLEAN := FALSE;

  v_self_claim_denied BOOLEAN := FALSE;
  v_claim_res JSONB;
  v_claim_rev_res JSONB;
  v_consumed_by_rows INT := -1;

  v_unauth_res JSONB;
  v_unauth_ok_count INT := 0;
  v_unauth_pair_rl INT := -1;
  v_unauth_target_rl INT := -1;
  v_unauth_11_denied BOOLEAN := FALSE;
  v_auth_fail_res JSONB;
  v_auth_fail_ok_count INT := 0;
  v_auth_fail_pair_rl INT := -1;
  v_auth_fail_target_rl INT := -1;
  v_auth_fail_11_denied BOOLEAN := FALSE;
  v_target_rl_denied BOOLEAN := FALSE;
  v_unknown_res JSONB;
  v_unknown_caller_rl INT := -1;

  v_bump_member_denied BOOLEAN := FALSE;
  v_bump_v0_denied BOOLEAN := FALSE;
  v_bump_ok BOOLEAN := FALSE;
  v_upg_res JSONB;
  v_resurr_del_denied BOOLEAN := FALSE;
  v_resurr_silent_denied BOOLEAN := FALSE;
  v_enc_ver_denied BOOLEAN := FALSE;
  v_msg_silent UUID := gen_random_uuid();

  v_all_sigs TEXT[] := ARRAY[
    'public.publish_v2_prekey_bundle(text,bigint,bigint,text,text,text,text,jsonb,jsonb,jsonb)',
    'public.claim_v2_prekey_bundle(uuid)',
    'public.can_access_v2_peer_bundle(uuid,uuid)',
    'public.get_my_v2_prekey_counts()',
    'public.register_device_v2(text,text,text,text,text)',
    'public.register_device(text,text,text,text,text)',
    'public.bump_group_epoch(uuid)',
    'public.get_user_inbox()',
    'public.upgrade_group_encryption_version(uuid)',
    'public.revoke_device(text)',
    'public.cleanup_my_duplicate_devices()',
    'public.list_my_devices()',
    'public.demote_group_admin(uuid,uuid)',
    'public.disband_group(uuid)',
    'public.leave_group(uuid)',
    'public.promote_group_admin(uuid,uuid)',
    'public.remove_group_member(uuid,uuid)',
    'public.transfer_group_ownership(uuid,uuid)',
    'public.update_group_permissions(uuid,boolean,boolean,boolean)',
    'public.hide_message_for_me(uuid)',
    'public.toggle_room_mute(uuid,boolean)',
    'public.mute_room_for_hours(uuid,integer)',
    'public.update_fcm_token(text)',
    'public.set_room_disappearing_override(uuid,integer)',
    'public.search_public_profiles(text)',
    'public.update_group_info(uuid,text,text,text)',
    'public.pin_group_message(uuid,uuid)',
    'public.is_active_unexpired_guardian(uuid,uuid,text)',
    'public.mark_room_read(uuid)',
    'public.soft_delete_message(uuid)',
    'public.toggle_reaction(uuid,text)',
    'public.update_last_seen()',
    'public.get_last_seen_for(uuid)',
    'public.is_blocked_by_me(uuid)',
    'public.log_sos_event(uuid,text,jsonb)',
    'public.invite_guardian(uuid,uuid,jsonb)',
    'public.accept_guardian_invite(uuid)',
    'public.rotate_invite_token()',
    'public.preview_invite_token(text)',
    'public.redeem_invite_token(text,jsonb)',
    'public.enable_2fa(text)',
    'public.disable_2fa()',
    'public.record_login_device(text)',
    'public.hide_all_room_calls(uuid)',
    'public.transition_call_status(uuid,text,timestamp with time zone,timestamp with time zone,integer)',
    'public.assert_active_v2_device(uuid,text,bigint)',
    'public.consume_edge_rate_limit(text,integer,integer)',
    'public.purge_expired_edge_rate_limits()',
    'public.notify_push_webhook()',
    'public.guard_calls_insert_defaults()',
    'public.guard_calls_monotonic_transition()',
    'public.enforce_room_encryption_v2()',
    'public.guard_messages_classification_immutable()'
  ];
  v_sig TEXT;
  v_oid OID;
  v_checked_sigs INT := 0;
  v_exposed_list TEXT := '';
  v_exposed_count INT := 0;
  v_pub_exec BOOLEAN;

  v_rl_ok BOOLEAN;
  v_rl_blocked BOOLEAN;
  v_rl_purged INT;
  v_rl_auth_denied BOOLEAN := FALSE;

  v_idx_count INT := 0;
  v_exp_non_ctrl TEXT := '';
  v_exp_auto_del TEXT := '';
  v_exp_silent_del TEXT := '';
  v_exp_sched_wipe TEXT := '';
  v_exp_pinned TEXT := '';
  v_explain_line TEXT;
  v_all_explain_ok BOOLEAN := FALSE;

  v_inbox_actual JSONB;
  v_inbox_expected JSONB;
  v_inbox_keys_ok BOOLEAN := FALSE;
  v_inbox_eq BOOLEAN := FALSE;

  v_i INT;
  v_arr JSONB := '[]'::jsonb;
BEGIN
  -- ── Fixture pengguna & room ─────────────────────────────────────────────────
  INSERT INTO auth.users (id, email, aud, role, created_at, updated_at) VALUES
    (v_caller, 'p199_c_' || v_caller::text || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_recv,   'p199_r_' || v_recv::text   || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_third,  'p199_t_' || v_third::text  || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_susp,   'p199_u_' || v_susp::text   || '@example.test', 'authenticated', 'authenticated', NOW(), NOW());

  INSERT INTO public.profiles (id, username, email, pin_hash, is_suspended) VALUES
    (v_caller, 'p199c' || left(v_caller::text, 8), 'p199_c_' || v_caller::text || '@example.test', 'pin', FALSE),
    (v_recv,   'p199r' || left(v_recv::text, 8),   'p199_r_' || v_recv::text   || '@example.test', 'pin', FALSE),
    (v_third,  'p199t' || left(v_third::text, 8),  'p199_t_' || v_third::text  || '@example.test', 'pin', FALSE),
    (v_susp,   'p199u' || left(v_susp::text, 8),   'p199_u_' || v_susp::text   || '@example.test', 'pin', TRUE)
  ON CONFLICT (id) DO NOTHING;
  UPDATE public.profiles SET is_suspended = TRUE WHERE id = v_susp;
  UPDATE public.profiles SET chat_invitation_mode = 'approved_only' WHERE id IN (v_caller, v_recv, v_third, v_susp);

  INSERT INTO public.chat_rooms (id, room_type, name, created_by, encryption_version, group_epoch) VALUES
    (v_room_normal,   'normal', 'P199 Normal', v_caller, 0, 1),
    (v_room_group_v0, 'group',  'P199 Grp V0', v_caller, 0, 1),
    (v_room_group_v2, 'group',  'P199 Grp V2', v_caller, 2, 1);

  INSERT INTO public.room_participants (room_id, profile_id, role, deleted_at, history_cleared_at, last_read_at) VALUES
    (v_room_normal,   v_caller, 'member', NULL,  NULL, NULL),
    (v_room_normal,   v_recv,   'member', NULL,  NULL, NULL),
    (v_room_normal,   v_third,  'member', NOW(), NULL, NULL),
    (v_room_group_v0, v_caller, 'owner',  NULL,  NOW() - INTERVAL '10 seconds', NULL),
    (v_room_group_v0, v_recv,   'member', NULL,  NULL, NULL),
    (v_room_group_v2, v_caller, 'owner',  NULL,  NULL, NULL),
    (v_room_group_v2, v_recv,   'member', NULL,  NULL, NULL);

  -- ── 01. Calls INSERT memaksa timestamp server & NULL/0 ──────────────────────
  v_now_ref := NOW();
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  INSERT INTO public.calls (
    room_id, caller_id, receiver_id, call_type, status,
    created_at, updated_at, started_at, ended_at, duration_seconds
  )
  VALUES (
    v_room_normal, v_caller, v_recv, 'voice', 'calling',
    v_now_ref - INTERVAL '5 days',
    v_now_ref + INTERVAL '5 days',
    v_now_ref - INTERVAL '2 hours',
    v_now_ref - INTERVAL '1 hour',
    3600
  )
  RETURNING * INTO v_ins_row;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  v_call_ins := v_ins_row.id;
  v_ins_ok := (
    ABS(EXTRACT(EPOCH FROM (v_ins_row.created_at - v_now_ref))) < 10
    AND ABS(EXTRACT(EPOCH FROM (v_ins_row.updated_at - v_now_ref))) < 10
    AND v_ins_row.started_at IS NULL
    AND v_ins_row.ended_at IS NULL
    AND v_ins_row.duration_seconds = 0
  );

  INSERT INTO _probe_199_results VALUES (
    '01_calls_insert_forces_server_defaults',
    CASE WHEN v_ins_ok THEN 'PASS' ELSE 'FAIL' END,
    format('created_delta=%ss updated_delta=%ss started=%s ended=%s dur=%s',
           round(EXTRACT(EPOCH FROM (v_ins_row.created_at - v_now_ref))::numeric, 2),
           round(EXTRACT(EPOCH FROM (v_ins_row.updated_at - v_now_ref))::numeric, 2),
           COALESCE(v_ins_row.started_at::text, 'NULL'),
           COALESCE(v_ins_row.ended_at::text, 'NULL'),
           v_ins_row.duration_seconds)
  );

  -- ── 02. Calls UPDATE memaksa updated_at=NOW() & beku pasca-terminal ─────────
  INSERT INTO public.calls (id, room_id, caller_id, receiver_id, call_type, status, created_at, updated_at)
  VALUES (v_call_upd, v_room_normal, v_caller, v_recv, 'voice', 'calling', NOW() - INTERVAL '30 seconds', NOW() - INTERVAL '30 seconds');

  v_now_ref := NOW();
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_recv, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  UPDATE public.calls SET status = 'ringing', updated_at = v_now_ref - INTERVAL '1 day' WHERE id = v_call_upd;
  SELECT updated_at INTO v_upd_past FROM public.calls WHERE id = v_call_upd;

  UPDATE public.calls SET status = 'answered', updated_at = v_now_ref + INTERVAL '1 day' WHERE id = v_call_upd;
  SELECT updated_at INTO v_upd_fut FROM public.calls WHERE id = v_call_upd;

  UPDATE public.calls SET status = 'ended', ended_at = v_now_ref WHERE id = v_call_upd;
  SELECT updated_at INTO v_upd_term_orig FROM public.calls WHERE id = v_call_upd;

  UPDATE public.calls SET status = 'ended', updated_at = v_now_ref + INTERVAL '2 days' WHERE id = v_call_upd;
  SELECT updated_at INTO v_upd_term_after FROM public.calls WHERE id = v_call_upd;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  v_upd_ok := (
    ABS(EXTRACT(EPOCH FROM (v_upd_past - v_now_ref))) < 10
    AND ABS(EXTRACT(EPOCH FROM (v_upd_fut - v_now_ref))) < 10
    AND v_upd_term_after = v_upd_term_orig
  );

  INSERT INTO _probe_199_results VALUES (
    '02_calls_update_forces_updated_at_now',
    CASE WHEN v_upd_ok THEN 'PASS' ELSE 'FAIL' END,
    format('past_delta=%ss fut_delta=%ss term_frozen=%s',
           round(EXTRACT(EPOCH FROM (v_upd_past - v_now_ref))::numeric, 2),
           round(EXTRACT(EPOCH FROM (v_upd_fut - v_now_ref))::numeric, 2),
           (v_upd_term_after = v_upd_term_orig))
  );

  -- ── 03. Calls: matriks peran, immutabilitas, post-terminal freeze, hide ─────
  INSERT INTO public.calls (id, room_id, caller_id, receiver_id, call_type, status, created_at)
  VALUES
    (v_call_id,   v_room_normal, v_caller, v_recv, 'video', 'calling', NOW() - INTERVAL '30 seconds'),
    (v_call_race, v_room_normal, v_caller, v_recv, 'voice', 'calling', NOW() - INTERVAL '30 seconds');

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;

  BEGIN
    UPDATE public.calls SET status = 'answered' WHERE id = v_call_id;
  EXCEPTION WHEN insufficient_privilege THEN
    v_caller_spoof_denied := TRUE;
  END;

  BEGIN
    UPDATE public.calls SET call_type = 'voice' WHERE id = v_call_id;
  EXCEPTION WHEN insufficient_privilege THEN
    v_immut_denied := TRUE;
  END;

  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_recv, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  UPDATE public.calls SET status = 'answered', started_at = NOW() - INTERVAL '10 seconds' WHERE id = v_call_id;
  UPDATE public.calls SET status = 'ended', ended_at = NOW() + INTERVAL '5 hours', duration_seconds = 99999 WHERE id = v_call_id;
  UPDATE public.calls SET status = 'declined', ended_at = NOW() WHERE id = v_call_race;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  UPDATE public.calls SET status = 'missed', duration_seconds = 7777 WHERE id = v_call_id;
  UPDATE public.calls SET status = 'missed' WHERE id = v_call_race;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  SELECT status, duration_seconds INTO v_status_after, v_dur_after FROM public.calls WHERE id = v_call_id;
  SELECT status INTO v_race_status FROM public.calls WHERE id = v_call_race;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_third, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    PERFORM public.hide_all_room_calls(v_room_normal);
  EXCEPTION WHEN insufficient_privilege THEN
    v_hide_denied := TRUE;
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  INSERT INTO _probe_199_results VALUES (
    '03_calls_role_matrix_immutability_and_post_terminal_freeze',
    CASE WHEN v_caller_spoof_denied AND v_immut_denied
          AND v_status_after = 'ended' AND v_dur_after BETWEEN 0 AND 20
          AND v_race_status = 'declined' AND v_hide_denied
         THEN 'PASS' ELSE 'FAIL' END,
    format('spoof_denied=%s immut=%s status=%s dur=%s race=%s hide_denied=%s',
           v_caller_spoof_denied, v_immut_denied, v_status_after, v_dur_after, v_race_status, v_hide_denied)
  );

  -- ── 04. Soft-revoke perangkat, cleanup duplikat, & list_my_devices ──────────
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  v_reg_res := public.register_device_v2('dev-199-a', 'fcm-199-a', 'HP A', 'android', '3.0.0');
  v_caller_epoch := (v_reg_res->>'device_epoch')::bigint;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  -- Seed baris duplikat aktif legacy (same device_label & platform) sebagai postgres
  -- agar cleanup_my_duplicate_devices() benar-benar menguji soft-revoke duplikat
  -- tanpa menaikkan active_device_epoch lewat register_device_v2 kedua.
  INSERT INTO public.user_devices (
    profile_id, device_id, fcm_token, device_label, platform, app_version,
    device_epoch, is_active, protocol_v2_active, last_seen_at
  )
  VALUES (
    v_caller, 'dev-199-dup', 'fcm-dup', 'HP A', 'android', '2.16.0',
    v_caller_epoch, TRUE, FALSE, NOW() - INTERVAL '1 hour'
  );

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  v_dup_revoked := public.cleanup_my_duplicate_devices();
  SELECT COUNT(*) INTO v_dup_active_cnt FROM public.list_my_devices();

  PERFORM public.publish_v2_prekey_bundle(
    'dev-199-a', v_caller_epoch, 1, repeat('x', 44), repeat('e', 44), repeat('p', 64), repeat('s', 88),
    jsonb_build_array(jsonb_build_object('key_id','k1','public_key',repeat('o',44),'signature',repeat('g',88))),
    '[]'::jsonb,
    jsonb_build_object('key_id','fb1','public_key',repeat('f',44),'signature',repeat('h',88))
  );
  PERFORM public.revoke_device('dev-199-a');
  SELECT COUNT(*) INTO v_list_cnt FROM public.list_my_devices();
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  SELECT EXISTS (
    SELECT 1 FROM public.user_devices
    WHERE profile_id = v_caller
      AND device_id = 'dev-199-dup'
      AND is_active IS FALSE
      AND fcm_token IS NULL
  ) INTO v_dup_soft_revoked;

  SELECT is_active, fcm_token INTO v_revoked_active, v_revoked_fcm
  FROM public.user_devices WHERE profile_id = v_caller AND device_id = 'dev-199-a';
  SELECT active_device_id, fcm_token INTO v_active_dev_after, v_profile_fcm_after
  FROM public.profiles WHERE id = v_caller;
  SELECT COUNT(*) INTO v_otk_left FROM public.v2_one_time_prekeys
  WHERE profile_id = v_caller AND device_id = 'dev-199-a' AND consumed_at IS NULL;

  INSERT INTO _probe_199_results VALUES (
    '04_soft_revoke_devices_and_list_my_devices',
    CASE WHEN v_dup_revoked >= 1 AND v_dup_soft_revoked AND v_dup_active_cnt = 1
          AND v_revoked_active IS FALSE AND v_revoked_fcm IS NULL
          AND v_otk_left = 0 AND v_list_cnt = 0
          AND v_active_dev_after IS NULL AND v_profile_fcm_after IS NULL
         THEN 'PASS' ELSE 'FAIL' END,
    format('dup_rev=%s dup_soft=%s dup_act=%s epoch=%s active=%s dev_fcm=%s otk=%s list=%s prof_dev=%s prof_fcm=%s',
           v_dup_revoked, v_dup_soft_revoked, v_dup_active_cnt, v_caller_epoch,
           v_revoked_active, v_revoked_fcm,
           v_otk_left, v_list_cnt, v_active_dev_after, v_profile_fcm_after)
  );

  -- ── 05. Hardening assert_active_v2_device & publish_v2_prekey_bundle ────────
  BEGIN
    PERFORM public.assert_active_v2_device(v_caller, 'dev-199-a', v_caller_epoch);
  EXCEPTION WHEN insufficient_privilege THEN
    v_assert_null_denied := TRUE;
  END;
  BEGIN
    PERFORM public.assert_active_v2_device(v_susp, 'dev-susp', 1);
  EXCEPTION WHEN insufficient_privilege THEN
    v_assert_susp_denied := TRUE;
  END;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_recv, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  v_reg_res := public.register_device_v2('dev-199-b', 'fcm-199-b', 'HP B', 'android', '3.0.0');
  v_recv_epoch := (v_reg_res->>'device_epoch')::bigint;

  BEGIN
    PERFORM public.publish_v2_prekey_bundle(
      'dev-199-b', v_recv_epoch, 1, repeat('x', 44), repeat('e', 44), repeat('p', 64), repeat('s', 88),
      '[]'::jsonb,
      jsonb_build_array(jsonb_build_object('key_id','pq1','public_key',repeat('q',64),'signature','')),
      NULL
    );
  EXCEPTION WHEN invalid_parameter_value THEN
    v_pub_pq_nosig_denied := TRUE;
  END;

  FOR v_i IN 1..101 LOOP
    v_arr := v_arr || jsonb_build_object('key_id','k'||v_i,'public_key',repeat('o',44),'signature',repeat('g',88));
  END LOOP;
  BEGIN
    PERFORM public.publish_v2_prekey_bundle(
      'dev-199-b', v_recv_epoch, 1, repeat('x', 44), repeat('e', 44), repeat('p', 64), repeat('s', 88),
      v_arr, '[]'::jsonb, NULL
    );
  EXCEPTION WHEN invalid_parameter_value THEN
    v_pub_over100_denied := TRUE;
  END;

  PERFORM public.publish_v2_prekey_bundle(
    'dev-199-b', v_recv_epoch, 1, repeat('x', 44), repeat('e', 44), repeat('p', 64), repeat('s', 88),
    jsonb_build_array(jsonb_build_object('key_id','b1','public_key',repeat('o',44),'signature',repeat('g',88))),
    jsonb_build_array(jsonb_build_object('key_id','p1','public_key',repeat('q',64),'signature',repeat('g',88))),
    jsonb_build_object('key_id','fb2','public_key',repeat('f',44),'signature',repeat('h',88))
  );
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  INSERT INTO _probe_199_results VALUES (
    '05_v2_assert_and_publish_hardening',
    CASE WHEN v_assert_null_denied AND v_assert_susp_denied
          AND v_pub_pq_nosig_denied AND v_pub_over100_denied
         THEN 'PASS' ELSE 'FAIL' END,
    format('a_null=%s a_susp=%s pq_nosig=%s over100=%s epoch=%s',
           v_assert_null_denied, v_assert_susp_denied, v_pub_pq_nosig_denied, v_pub_over100_denied, v_recv_epoch)
  );

  -- ── 06. Claim: self-claim 42501, revoked ok=false/P0002, DELETE ... RETURNING
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_recv, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_recv);
  EXCEPTION WHEN insufficient_privilege THEN
    v_self_claim_denied := TRUE;
  END;
  v_claim_rev_res := public.claim_v2_prekey_bundle(v_caller);
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  v_claim_res := public.claim_v2_prekey_bundle(v_recv);
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  SELECT COUNT(*) INTO v_consumed_by_rows
  FROM public.v2_one_time_prekeys WHERE consumed_by IS NOT NULL;

  INSERT INTO _probe_199_results VALUES (
    '06_claim_self_revoked_and_delete_returning',
    CASE WHEN v_self_claim_denied
          AND (v_claim_rev_res->>'ok')::boolean IS FALSE
          AND v_claim_rev_res->>'error_code' = 'P0002'
          AND (v_claim_res->>'ok')::boolean IS TRUE
          AND v_claim_res->>'olm_otk' IS NOT NULL
          AND v_consumed_by_rows = 0
         THEN 'PASS' ELSE 'FAIL' END,
    format('self=%s rev_ok=%s rev_code=%s claim_ok=%s consumed_by=%s',
           v_self_claim_denied, v_claim_rev_res->>'ok', v_claim_rev_res->>'error_code',
           v_claim_res->>'ok', v_consumed_by_rows)
  );

  -- ── 07. Rate limit claim gagal tersimpan tanpa rollback ─────────────────────
  DELETE FROM public.v2_prekey_claim_rate_limits
  WHERE (caller_id = v_third AND target_id = v_recv)
     OR (caller_id = v_recv AND target_id = v_caller)
     OR (caller_id = v_caller AND target_id = v_recv);
  DELETE FROM public.v2_prekey_claim_target_rate_limits
  WHERE target_id IN (v_recv, v_caller);
  DELETE FROM public.v2_prekey_claim_caller_rate_limits
  WHERE caller_id = v_caller;

  -- (a) 10x klaim gagal tanpa relasi (v_third -> v_recv): pair RL=10, target RL tidak tercemar
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_third, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  FOR v_i IN 1..10 LOOP
    v_unauth_res := public.claim_v2_prekey_bundle(v_recv);
    IF (v_unauth_res->>'ok')::boolean IS FALSE AND v_unauth_res->>'error_code' = '42501' THEN
      v_unauth_ok_count := v_unauth_ok_count + 1;
    END IF;
  END LOOP;
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_recv);
  EXCEPTION WHEN insufficient_privilege THEN
    v_unauth_11_denied := TRUE;
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  SELECT COALESCE((SELECT claim_count FROM public.v2_prekey_claim_rate_limits WHERE caller_id = v_third AND target_id = v_recv), 0)
    INTO v_unauth_pair_rl;
  SELECT COALESCE((SELECT claim_count FROM public.v2_prekey_claim_target_rate_limits WHERE target_id = v_recv), 0)
    INTO v_unauth_target_rl;

  -- (b) 10x klaim gagal berelasi ke perangkat dicabut (v_recv -> v_caller): pair RL=10 & target RL=10
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_recv, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  FOR v_i IN 1..10 LOOP
    v_auth_fail_res := public.claim_v2_prekey_bundle(v_caller);
    IF (v_auth_fail_res->>'ok')::boolean IS FALSE AND v_auth_fail_res->>'error_code' = 'P0002' THEN
      v_auth_fail_ok_count := v_auth_fail_ok_count + 1;
    END IF;
  END LOOP;
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_caller);
  EXCEPTION WHEN insufficient_privilege THEN
    v_auth_fail_11_denied := TRUE;
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  SELECT COALESCE((SELECT claim_count FROM public.v2_prekey_claim_rate_limits WHERE caller_id = v_recv AND target_id = v_caller), 0)
    INTO v_auth_fail_pair_rl;
  SELECT COALESCE((SELECT claim_count FROM public.v2_prekey_claim_target_rate_limits WHERE target_id = v_caller), 0)
    INTO v_auth_fail_target_rl;

  -- (c) Global target RL = 30 menolak klaim berelasi berikutnya
  INSERT INTO public.v2_prekey_claim_target_rate_limits (target_id, window_started_at, claim_count)
  VALUES (v_recv, NOW(), 30)
  ON CONFLICT (target_id) DO UPDATE SET window_started_at = NOW(), claim_count = 30;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_recv);
  EXCEPTION WHEN insufficient_privilege THEN
    v_target_rl_denied := TRUE;
  END;

  -- (d) UUID target tak dikenal menaikkan caller RL tanpa rollback dan mengembalikan 42501 seragam
  v_unknown_res := public.claim_v2_prekey_bundle(v_unknown);
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  SELECT COALESCE((SELECT claim_count FROM public.v2_prekey_claim_caller_rate_limits WHERE caller_id = v_caller), 0)
    INTO v_unknown_caller_rl;

  INSERT INTO _probe_199_results VALUES (
    '07_claim_failed_rate_limit_persists_without_rollback',
    CASE WHEN v_unauth_ok_count = 10 AND v_unauth_pair_rl = 10 AND v_unauth_target_rl = 0 AND v_unauth_11_denied
          AND v_auth_fail_ok_count = 10 AND v_auth_fail_pair_rl = 10 AND v_auth_fail_target_rl = 10 AND v_auth_fail_11_denied
          AND v_target_rl_denied
          AND (v_unknown_res->>'ok')::boolean IS FALSE AND v_unknown_res->>'error_code' = '42501'
          AND v_unknown_caller_rl = 1
         THEN 'PASS' ELSE 'FAIL' END,
    format('unauth=(ok=%s pair=%s tgt=%s d11=%s) auth_fail=(ok=%s pair=%s tgt=%s d11=%s) trl=%s unk=(code=%s crl=%s)',
           v_unauth_ok_count, v_unauth_pair_rl, v_unauth_target_rl, v_unauth_11_denied,
           v_auth_fail_ok_count, v_auth_fail_pair_rl, v_auth_fail_target_rl, v_auth_fail_11_denied,
           v_target_rl_denied, v_unknown_res->>'error_code', v_unknown_caller_rl)
  );

  -- Hapus v_third sesudah Skenario 03 & 07 selesai agar INSERT pesan di Skenario 08
  -- tidak memicu handle_new_message_restore_rooms() (migrasi 140) yang mengembalikan
  -- deleted_at = NULL dan membuat direct_counterparts di Skenario 12 non-deterministik.
  DELETE FROM public.room_participants
  WHERE room_id = v_room_normal AND profile_id = v_third;

  -- ── 08. bump_group_epoch, upgrade, anti-resurrection, & CHECK 0..2 ──────────
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_recv, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    PERFORM public.bump_group_epoch(v_room_group_v2);
  EXCEPTION WHEN insufficient_privilege THEN
    v_bump_member_denied := TRUE;
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    PERFORM public.bump_group_epoch(v_room_group_v0);
  EXCEPTION WHEN insufficient_privilege THEN
    v_bump_v0_denied := TRUE;
  END;
  v_bump_ok := ((public.bump_group_epoch(v_room_group_v2)->>'group_epoch')::int = 2);
  v_upg_res := public.upgrade_group_encryption_version(v_room_group_v0);

  INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, is_encrypted, is_deleted, encryption_version)
  VALUES (v_msg_del, v_room_normal, v_caller, '', 'text', FALSE, TRUE, 0);
  BEGIN
    UPDATE public.messages SET is_deleted = FALSE WHERE id = v_msg_del;
  EXCEPTION WHEN insufficient_privilege THEN
    v_resurr_del_denied := TRUE;
  END;

  INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, is_encrypted, is_silent_deleted, encryption_version)
  VALUES (v_msg_silent, v_room_normal, v_caller, '', 'text', FALSE, TRUE, 0);
  BEGIN
    UPDATE public.messages SET is_silent_deleted = FALSE WHERE id = v_msg_silent;
  EXCEPTION WHEN insufficient_privilege THEN
    v_resurr_silent_denied := TRUE;
  END;

  BEGIN
    INSERT INTO public.messages (room_id, sender_id, content, msg_type, is_encrypted, encryption_version)
    VALUES (v_room_normal, v_caller, 'x', 'text', TRUE, 3);
  EXCEPTION WHEN check_violation OR insufficient_privilege THEN
    v_enc_ver_denied := TRUE;
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  INSERT INTO _probe_199_results VALUES (
    '08_bump_epoch_upgrade_anti_resurrection_and_check_range',
    CASE WHEN v_bump_member_denied AND v_bump_v0_denied AND v_bump_ok
          AND (v_upg_res->>'success')::boolean IS TRUE
          AND v_resurr_del_denied AND v_resurr_silent_denied AND v_enc_ver_denied
         THEN 'PASS' ELSE 'FAIL' END,
    format('bump_mem=%s bump_v0=%s bump_ok=%s upg=%s del=%s silent=%s range=%s',
           v_bump_member_denied, v_bump_v0_denied, v_bump_ok,
           v_upg_res->>'encryption_version', v_resurr_del_denied,
           v_resurr_silent_denied, v_enc_ver_denied)
  );

  -- ── 09. Grants anon & PUBLIC dicabut pada seluruh RPC / trigger Bagian 7 ────
  FOREACH v_sig IN ARRAY v_all_sigs LOOP
    v_oid := to_regprocedure(v_sig);
    IF v_oid IS NOT NULL THEN
      v_checked_sigs := v_checked_sigs + 1;
      SELECT EXISTS (
        SELECT 1
        FROM pg_proc p
        CROSS JOIN LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
        WHERE p.oid = v_oid
          AND a.grantee = 0
          AND a.privilege_type = 'EXECUTE'
      ) INTO v_pub_exec;

      IF has_function_privilege('anon', v_oid, 'EXECUTE') OR v_pub_exec THEN
        v_exposed_count := v_exposed_count + 1;
        v_exposed_list := v_exposed_list || v_sig || ' (anon='
          || has_function_privilege('anon', v_oid, 'EXECUTE')::text
          || ',public=' || v_pub_exec::text || '); ';
      END IF;
    END IF;
  END LOOP;

  INSERT INTO _probe_199_results VALUES (
    '09_grants_anon_and_public_revoked_all_rpcs',
    CASE WHEN v_checked_sigs > 0 AND v_exposed_count = 0 THEN 'PASS' ELSE 'FAIL' END,
    format('checked=%s exposed=%s %s', v_checked_sigs, v_exposed_count, left(v_exposed_list, 300))
  );

  -- ── 10. DB edge rate limit khusus service_role ──────────────────────────────
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    PERFORM public.consume_edge_rate_limit('probe:1', 2, 60);
  EXCEPTION WHEN insufficient_privilege THEN
    v_rl_auth_denied := TRUE;
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  PERFORM set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, TRUE);
  SET LOCAL ROLE service_role;
  v_rl_ok := public.consume_edge_rate_limit('probe:199', 1, 60);
  v_rl_blocked := public.consume_edge_rate_limit('probe:199', 1, 60);
  UPDATE public.edge_rate_limits SET expires_at = NOW() - INTERVAL '1 minute' WHERE bucket_key = 'probe:199';
  v_rl_purged := public.purge_expired_edge_rate_limits();
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  INSERT INTO _probe_199_results VALUES (
    '10_edge_rate_limit_service_role_only',
    CASE WHEN v_rl_auth_denied AND v_rl_ok AND NOT v_rl_blocked AND v_rl_purged >= 1
         THEN 'PASS' ELSE 'FAIL' END,
    format('auth_denied=%s ok=%s blocked=%s purged=%s',
           v_rl_auth_denied, v_rl_ok, v_rl_blocked, v_rl_purged)
  );

  -- ── 11. 7 indeks baru ada & EXPLAIN memakai seluruh 5 partial index ─────────
  SELECT COUNT(*) INTO v_idx_count
  FROM pg_indexes
  WHERE schemaname = 'public'
    AND indexname IN (
      'idx_calls_room_created_at',
      'idx_calls_receiver_status_created_at',
      'idx_calls_caller_created_at',
      'idx_messages_auto_delete_at_partial',
      'idx_messages_silent_deleted_at_partial',
      'idx_chat_rooms_scheduled_wipe_partial',
      'idx_chat_rooms_pinned_message_partial'
    );

  SET LOCAL enable_seqscan = OFF;
  FOR v_explain_line IN EXECUTE format(
    'EXPLAIN SELECT m.id FROM public.messages m WHERE m.room_id = %L::uuid AND m.is_deleted = FALSE AND m.is_silent_deleted = FALSE AND m.is_control_event = FALSE ORDER BY m.created_at DESC LIMIT 1',
    v_room_normal
  )
  LOOP
    v_exp_non_ctrl := v_exp_non_ctrl || v_explain_line || ' | ';
  END LOOP;

  FOR v_explain_line IN EXECUTE
    'EXPLAIN SELECT m.id FROM public.messages m WHERE m.auto_delete_at IS NOT NULL AND m.auto_delete_at <= NOW() ORDER BY m.auto_delete_at ASC LIMIT 10'
  LOOP
    v_exp_auto_del := v_exp_auto_del || v_explain_line || ' | ';
  END LOOP;

  FOR v_explain_line IN EXECUTE
    'EXPLAIN SELECT m.id FROM public.messages m WHERE m.is_silent_deleted = TRUE AND m.deleted_at IS NOT NULL AND m.deleted_at <= NOW() ORDER BY m.deleted_at ASC LIMIT 10'
  LOOP
    v_exp_silent_del := v_exp_silent_del || v_explain_line || ' | ';
  END LOOP;

  FOR v_explain_line IN EXECUTE
    'EXPLAIN SELECT cr.id FROM public.chat_rooms cr WHERE cr.scheduled_wipe_target_at IS NOT NULL AND cr.scheduled_wipe_target_at <= NOW() ORDER BY cr.scheduled_wipe_target_at ASC LIMIT 10'
  LOOP
    v_exp_sched_wipe := v_exp_sched_wipe || v_explain_line || ' | ';
  END LOOP;

  FOR v_explain_line IN EXECUTE format(
    'EXPLAIN SELECT cr.id FROM public.chat_rooms cr WHERE cr.pinned_message_id IS NOT NULL AND cr.pinned_message_id = %L::uuid',
    v_msg_del
  )
  LOOP
    v_exp_pinned := v_exp_pinned || v_explain_line || ' | ';
  END LOOP;
  SET LOCAL enable_seqscan = ON;

  v_all_explain_ok := (
    v_exp_non_ctrl ILIKE '%idx_messages_room_non_control_created%'
    AND v_exp_auto_del ILIKE '%idx_messages_auto_delete_at_partial%'
    AND v_exp_silent_del ILIKE '%idx_messages_silent_deleted_at_partial%'
    AND v_exp_sched_wipe ILIKE '%idx_chat_rooms_scheduled_wipe_partial%'
    AND v_exp_pinned ILIKE '%idx_chat_rooms_pinned_message_partial%'
  );

  INSERT INTO _probe_199_results VALUES (
    '11_indexes_exist_and_explain_partial_indexes',
    CASE WHEN v_idx_count = 7 AND v_all_explain_ok THEN 'PASS' ELSE 'FAIL' END,
    format('idx=%s/7 non_ctrl=%s auto_del=%s silent_del=%s wipe=%s pinned=%s%s',
           v_idx_count,
           (v_exp_non_ctrl ILIKE '%idx_messages_room_non_control_created%'),
           (v_exp_auto_del ILIKE '%idx_messages_auto_delete_at_partial%'),
           (v_exp_silent_del ILIKE '%idx_messages_silent_deleted_at_partial%'),
           (v_exp_sched_wipe ILIKE '%idx_chat_rooms_scheduled_wipe_partial%'),
           (v_exp_pinned ILIKE '%idx_chat_rooms_pinned_message_partial%'),
           CASE WHEN NOT v_all_explain_ok THEN
             ' plans=['
             || CASE WHEN v_exp_non_ctrl NOT ILIKE '%idx_messages_room_non_control_created%' THEN 'non_ctrl:' || left(v_exp_non_ctrl, 120) || ' ' ELSE '' END
             || CASE WHEN v_exp_auto_del NOT ILIKE '%idx_messages_auto_delete_at_partial%' THEN 'auto_del:' || left(v_exp_auto_del, 120) || ' ' ELSE '' END
             || CASE WHEN v_exp_silent_del NOT ILIKE '%idx_messages_silent_deleted_at_partial%' THEN 'silent_del:' || left(v_exp_silent_del, 120) || ' ' ELSE '' END
             || CASE WHEN v_exp_sched_wipe NOT ILIKE '%idx_chat_rooms_scheduled_wipe_partial%' THEN 'wipe:' || left(v_exp_sched_wipe, 120) || ' ' ELSE '' END
             || CASE WHEN v_exp_pinned NOT ILIKE '%idx_chat_rooms_pinned_message_partial%' THEN 'pinned:' || left(v_exp_pinned, 120) ELSE '' END
             || ']'
           ELSE '' END)
  );

  -- ── 12. Ekuivalensi penuh get_user_inbox LATERAL vs DISTINCT ON (migrasi 175)
  INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, is_encrypted, is_control_event, encryption_version, created_at) VALUES
    (v_msg_norm,        v_room_normal,   v_recv, 'halo normal', 'text',   FALSE, FALSE, 0, NOW() - INTERVAL '50 seconds'),
    (v_msg_hidden,      v_room_normal,   v_recv, 'tersembunyi', 'text',   FALSE, FALSE, 0, NOW() - INTERVAL '35 seconds'),
    (v_msg_ctrl,        v_room_normal,   v_recv, 'ctrl',        'system', TRUE,  TRUE,  0, NOW() - INTERVAL '1 second'),
    (v_msg_old_cleared, v_room_group_v0, v_recv, 'pra-clear',   'text',   TRUE,  FALSE, 1, NOW() - INTERVAL '40 seconds'),
    (v_msg_grp0_vis,    v_room_group_v0, v_recv, 'pasca-clear', 'text',   TRUE,  FALSE, 1, NOW() - INTERVAL '5 seconds');

  INSERT INTO public.hidden_messages (profile_id, message_id)
  VALUES (v_caller, v_msg_hidden);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  v_inbox_actual := public.get_user_inbox();
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  -- Kueri referensi identik Migrasi 175 (DISTINCT ON) untuk perbandingan isi & urutan
  WITH my_rooms AS (
      SELECT
          rp.room_id,
          rp.is_muted,
          rp.is_archived,
          rp.last_read_at,
          rp.history_cleared_at,
          cr.room_type,
          cr.name AS group_name,
          cr.avatar_url AS group_avatar_url,
          COALESCE(cr.encryption_version, 0) AS encryption_version,
          COALESCE(cr.group_epoch, 1) AS group_epoch
      FROM public.room_participants rp
      JOIN public.chat_rooms cr ON cr.id = rp.room_id
      WHERE rp.profile_id = v_caller
        AND rp.deleted_at IS NULL
  ),
  me AS (
      SELECT display_name, full_name, username, avatar_url
      FROM public.public_profiles
      WHERE id = v_caller
  ),
  direct_counterparts AS (
      SELECT DISTINCT ON (mr.room_id)
          mr.room_id,
          p.id AS other_user_id,
          p.username,
          p.full_name,
          p.display_name,
          p.avatar_url,
          other_rp.last_read_at AS other_last_read_at
      FROM my_rooms mr
      JOIN public.room_participants other_rp
          ON other_rp.room_id = mr.room_id
         AND other_rp.profile_id != v_caller
      JOIN public.public_profiles p
          ON p.id = other_rp.profile_id
      WHERE mr.room_type != 'group'
      ORDER BY mr.room_id, other_rp.deleted_at NULLS FIRST
  ),
  group_member_counts AS (
      SELECT
          mr.room_id,
          COUNT(DISTINCT grp.profile_id)::INT AS member_count
      FROM my_rooms mr
      JOIN public.room_participants grp
          ON grp.room_id = mr.room_id
         AND grp.deleted_at IS NULL
      WHERE mr.room_type = 'group'
      GROUP BY mr.room_id
  ),
  unread_counts AS (
      SELECT
          mr.room_id,
          COUNT(m.id)::INT AS unread_count
      FROM my_rooms mr
      JOIN public.messages m
          ON m.room_id = mr.room_id
         AND m.sender_id != v_caller
         AND m.is_deleted = FALSE
         AND m.is_silent_deleted = FALSE
         AND COALESCE(m.is_control_event, FALSE) = FALSE
         AND NOT (m.msg_type = 'system' AND m.is_encrypted = TRUE)
         AND NOT EXISTS (
             SELECT 1 FROM public.hidden_messages hm
             WHERE hm.message_id = m.id
               AND hm.profile_id = v_caller
         )
         AND (mr.last_read_at IS NULL OR m.created_at > mr.last_read_at)
         AND (mr.history_cleared_at IS NULL OR m.created_at > mr.history_cleared_at)
      GROUP BY mr.room_id
  ),
  last_messages AS (
      SELECT DISTINCT ON (m.room_id)
          mr.room_id,
          m.id AS message_id,
          m.sender_id,
          m.content,
          m.media_url,
          m.msg_type,
          m.is_view_once,
          m.is_opened,
          m.opened_at,
          m.reply_to_id,
          m.is_encrypted,
          COALESCE(m.encryption_version, 0) AS encryption_version,
          m.created_at,
          m.updated_at
      FROM my_rooms mr
      JOIN public.messages m
          ON m.room_id = mr.room_id
         AND m.is_deleted = FALSE
         AND m.is_silent_deleted = FALSE
         AND COALESCE(m.is_control_event, FALSE) = FALSE
         AND NOT (m.msg_type = 'system' AND m.is_encrypted = TRUE)
         AND NOT EXISTS (
             SELECT 1 FROM public.hidden_messages hm
             WHERE hm.message_id = m.id
               AND hm.profile_id = v_caller
         )
         AND (mr.history_cleared_at IS NULL OR m.created_at > mr.history_cleared_at)
      ORDER BY m.room_id, m.created_at DESC
  )
  SELECT COALESCE(
      jsonb_agg(
          jsonb_build_object(
              'id', mr.room_id,
              'roomType', mr.room_type,
              'isGroup', (mr.room_type = 'group'),
              'isGuardian', (mr.room_type = 'guardian'),
              'isMuted', COALESCE(mr.is_muted, FALSE),
              'isArchived', COALESCE(mr.is_archived, FALSE),
              'encryptionVersion', mr.encryption_version,
              'groupEpoch', mr.group_epoch,
              'otherUserId', CASE
                  WHEN mr.room_type = 'group' THEN v_caller::TEXT
                  ELSE COALESCE(dc.other_user_id::TEXT, v_caller::TEXT)
              END,
              'otherLastReadAt', CASE
                  WHEN mr.room_type = 'group' THEN NULL
                  ELSE dc.other_last_read_at
              END,
              'name', CASE
                  WHEN mr.room_type = 'group' THEN
                      COALESCE(NULLIF(mr.group_name, ''), 'Grup Mekaar')
                  ELSE
                      COALESCE(NULLIF(dc.display_name, ''), NULLIF(dc.full_name, ''), NULLIF(dc.username, ''), NULLIF(me.display_name, ''), NULLIF(me.full_name, ''), NULLIF(me.username, ''), 'User')
              END,
              'avatar', CASE
                  WHEN mr.room_type = 'group' THEN
                      UPPER(SUBSTRING(COALESCE(NULLIF(mr.group_name, ''), 'G'), 1, 1))
                  ELSE
                      UPPER(SUBSTRING(COALESCE(NULLIF(dc.display_name, ''), NULLIF(dc.full_name, ''), NULLIF(dc.username, ''), NULLIF(me.display_name, ''), NULLIF(me.full_name, ''), NULLIF(me.username, ''), 'U'), 1, 1))
              END,
              'avatarUrl', CASE
                  WHEN mr.room_type = 'group' THEN mr.group_avatar_url
                  ELSE COALESCE(dc.avatar_url, me.avatar_url)
              END,
              'memberCount', COALESCE(gmc.member_count, 0),
              'unreadCount', COALESCE(uc.unread_count, 0),
              'timestamp', lm.created_at,
              'lastMessage', CASE
                  WHEN lm.message_id IS NOT NULL THEN jsonb_build_object(
                      'id', lm.message_id,
                      'roomId', lm.room_id,
                      'senderId', lm.sender_id,
                      'content', lm.content,
                      'mediaUrl', lm.media_url,
                      'msgType', lm.msg_type,
                      'type', lm.msg_type,
                      'isViewOnce', lm.is_view_once,
                      'isOpened', lm.is_opened,
                      'openedAt', lm.opened_at,
                      'replyToId', lm.reply_to_id,
                      'isEncrypted', lm.is_encrypted,
                      'encryptionVersion', lm.encryption_version,
                      'createdAt', lm.created_at,
                      'updatedAt', lm.updated_at
                  )
                  ELSE NULL
              END
          )
          ORDER BY COALESCE(lm.created_at, '1970-01-01'::TIMESTAMPTZ) DESC
      ),
      '[]'::JSONB
  )
  INTO v_inbox_expected
  FROM my_rooms mr
  LEFT JOIN direct_counterparts dc ON dc.room_id = mr.room_id
  LEFT JOIN group_member_counts gmc ON gmc.room_id = mr.room_id
  LEFT JOIN unread_counts uc ON uc.room_id = mr.room_id
  LEFT JOIN last_messages lm ON lm.room_id = mr.room_id
  LEFT JOIN me ON true;

  v_inbox_eq := (v_inbox_actual = v_inbox_expected);
  SELECT (
    jsonb_array_length(v_inbox_actual) = 3
    AND v_inbox_actual->0->>'id' = v_room_group_v0::text
    AND v_inbox_actual->0->'lastMessage'->>'id' = v_msg_grp0_vis::text
    AND (v_inbox_actual->0->>'unreadCount')::int = 1
    AND v_inbox_actual->1->>'id' = v_room_normal::text
    AND v_inbox_actual->1->'lastMessage'->>'id' = v_msg_norm::text
    AND (v_inbox_actual->1->>'unreadCount')::int = 1
    AND v_inbox_actual->2->>'id' = v_room_group_v2::text
    AND v_inbox_actual->2->'lastMessage' = 'null'::jsonb
  ) INTO v_inbox_keys_ok;

  INSERT INTO _probe_199_results VALUES (
    '12_inbox_equivalence_keys_values_and_order',
    CASE WHEN v_inbox_eq AND v_inbox_keys_ok THEN 'PASS' ELSE 'FAIL' END,
    format('eq=%s rooms=%s order_ok=%s u0=%s u1=%s',
           v_inbox_eq, jsonb_array_length(v_inbox_actual), v_inbox_keys_ok,
           v_inbox_actual->0->>'unreadCount', v_inbox_actual->1->>'unreadCount')
  );
END;
$$;

SELECT scenario, status, detail
FROM _probe_199_results
ORDER BY scenario;

ROLLBACK;
