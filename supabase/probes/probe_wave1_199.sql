-- ==============================================================================
-- probe_wave1_199.sql
-- Verifikasi rollback-safe untuk migrasi
--   199_wave1_calls_devices_v2_rpcs_edge_rl_and_perf.sql
--
-- Prasyarat:
--   - Migrasi 199 sudah diterapkan di proyek Supabase target via Supabase CLI.
--   - Dijalankan sebagai role pemilik/postgres di SQL Editor atau CLI.
-- Hasil yang diharapkan:
--   - Seluruh baris scenario berstatus PASS.
--   - Seluruh mutasi di-rollback otomatis (ROLLBACK di akhir).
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

  v_room_normal UUID := gen_random_uuid();
  v_room_group_v0 UUID := gen_random_uuid();
  v_room_group_v2 UUID := gen_random_uuid();

  v_call_id UUID := gen_random_uuid();
  v_call_race UUID := gen_random_uuid();
  v_msg_del UUID := gen_random_uuid();
  v_msg_norm UUID := gen_random_uuid();
  v_msg_ctrl UUID := gen_random_uuid();

  v_ok BOOLEAN;
  v_caller_spoof_denied BOOLEAN := FALSE;
  v_immut_denied BOOLEAN := FALSE;
  v_dur_after INT := -1;
  v_status_after TEXT;
  v_race_status TEXT;
  v_hide_denied BOOLEAN := FALSE;

  v_list_cnt INT := 0;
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
  v_claim_revoked_denied BOOLEAN := FALSE;
  v_claim_res JSONB;
  v_consumed_by_rows INT := -1;
  v_target_rl_denied BOOLEAN := FALSE;

  v_bump_member_denied BOOLEAN := FALSE;
  v_bump_ok BOOLEAN := FALSE;
  v_upg_res JSONB;
  v_resurr_denied BOOLEAN := FALSE;
  v_enc_ver_denied BOOLEAN := FALSE;

  v_anon_exposed INT := -1;
  v_rl_ok BOOLEAN;
  v_rl_blocked BOOLEAN;
  v_rl_purged INT;
  v_rl_auth_denied BOOLEAN := FALSE;

  v_idx_count INT := 0;
  v_inbox_json JSONB;
  v_inbox_keys_ok BOOLEAN := FALSE;
  v_explain_text TEXT := '';
  v_explain_line TEXT;
  v_i INT;
  v_arr JSONB := '[]'::jsonb;
BEGIN
  -- ── Fixture pengguna ────────────────────────────────────────────────────────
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

  INSERT INTO public.chat_rooms (id, room_type, name, created_by, encryption_version, group_epoch) VALUES
    (v_room_normal,   'normal', 'P199 Normal', v_caller, 0, 1),
    (v_room_group_v0, 'group',  'P199 Grp V0', v_caller, 0, 1),
    (v_room_group_v2, 'group',  'P199 Grp V2', v_caller, 2, 1);

  INSERT INTO public.room_participants (room_id, profile_id, role, deleted_at) VALUES
    (v_room_normal,   v_caller, 'member', NULL),
    (v_room_normal,   v_recv,   'member', NULL),
    (v_room_normal,   v_third,  'member', NOW()),
    (v_room_group_v0, v_caller, 'owner',  NULL),
    (v_room_group_v0, v_recv,   'member', NULL),
    (v_room_group_v2, v_caller, 'owner',  NULL),
    (v_room_group_v2, v_recv,   'member', NULL);

  -- ── 01. Calls: matriks peran, immutabilitas, post-terminal freeze, clamp ────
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

  -- Receiver menjawab lalu mengakhiri panggilan; caller mencoba memompa duration_seconds
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_recv, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  UPDATE public.calls SET status = 'answered', started_at = NOW() - INTERVAL '10 seconds' WHERE id = v_call_id;
  UPDATE public.calls SET status = 'ended', ended_at = NOW() + INTERVAL '5 hours', duration_seconds = 99999 WHERE id = v_call_id;
  -- Balapan: receiver menolak v_call_race lebih dulu
  UPDATE public.calls SET status = 'declined', ended_at = NOW() WHERE id = v_call_race;
  RESET ROLE;

  -- Caller mencoba update pasca-terminal (tidak boleh error, seluruh kolom tetap beku)
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  UPDATE public.calls SET status = 'missed', duration_seconds = 7777 WHERE id = v_call_id;
  UPDATE public.calls SET status = 'missed' WHERE id = v_call_race;
  RESET ROLE;

  SELECT status, duration_seconds INTO v_status_after, v_dur_after FROM public.calls WHERE id = v_call_id;
  SELECT status INTO v_race_status FROM public.calls WHERE id = v_call_race;

  -- hide_all_room_calls menolak mantan peserta (deleted_at IS NOT NULL)
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_third, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    PERFORM public.hide_all_room_calls(v_room_normal);
  EXCEPTION WHEN insufficient_privilege THEN
    v_hide_denied := TRUE;
  END;
  RESET ROLE;

  INSERT INTO _probe_199_results VALUES (
    '01_calls_matriks_post_terminal_dan_hide',
    CASE WHEN v_caller_spoof_denied AND v_immut_denied
          AND v_status_after = 'ended' AND v_dur_after BETWEEN 0 AND 20
          AND v_race_status = 'declined' AND v_hide_denied
         THEN 'PASS' ELSE 'FAIL' END,
    format('spoof_denied=%s immut=%s status=%s dur=%s race=%s hide_denied=%s',
           v_caller_spoof_denied, v_immut_denied, v_status_after, v_dur_after, v_race_status, v_hide_denied)
  );

  -- ── 02. Soft-revoke perangkat + list_my_devices ─────────────────────────────
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  PERFORM public.register_device_v2('dev-199-a', 'fcm-199-a', 'HP A', 'android', '3.0.0');
  PERFORM public.publish_v2_prekey_bundle(
    'dev-199-a', 1, 1, repeat('x', 44), repeat('e', 44), repeat('p', 64), repeat('s', 88),
    jsonb_build_array(jsonb_build_object('key_id','k1','public_key',repeat('o',44),'signature',repeat('g',88))),
    '[]'::jsonb,
    jsonb_build_object('key_id','fb1','public_key',repeat('f',44),'signature',repeat('h',88))
  );
  PERFORM public.revoke_device('dev-199-a');
  SELECT COUNT(*) INTO v_list_cnt FROM public.list_my_devices();
  RESET ROLE;

  SELECT is_active, fcm_token INTO v_revoked_active, v_revoked_fcm
  FROM public.user_devices WHERE profile_id = v_caller AND device_id = 'dev-199-a';
  SELECT active_device_id, fcm_token INTO v_active_dev_after, v_profile_fcm_after
  FROM public.profiles WHERE id = v_caller;
  SELECT COUNT(*) INTO v_otk_left FROM public.v2_one_time_prekeys
  WHERE profile_id = v_caller AND device_id = 'dev-199-a' AND consumed_at IS NULL;

  INSERT INTO _probe_199_results VALUES (
    '02_soft_revoke_dan_list_bersih',
    CASE WHEN v_revoked_active IS FALSE AND v_revoked_fcm IS NULL
          AND v_otk_left = 0 AND v_list_cnt = 0
          AND v_active_dev_after IS NULL AND v_profile_fcm_after IS NULL
         THEN 'PASS' ELSE 'FAIL' END,
    format('active=%s dev_fcm=%s otk=%s list=%s prof_dev=%s prof_fcm=%s',
           v_revoked_active, v_revoked_fcm, v_otk_left, v_list_cnt, v_active_dev_after, v_profile_fcm_after)
  );

  -- ── 03. Hardening RPC v2: assert/publish/claim/target-rl ───────────────────
  BEGIN
    PERFORM public.assert_active_v2_device(v_caller, 'dev-199-a', 1);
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
  PERFORM public.register_device_v2('dev-199-b', 'fcm-199-b', 'HP B', 'android', '3.0.0');

  BEGIN
    PERFORM public.publish_v2_prekey_bundle(
      'dev-199-b', 1, 1, repeat('x', 44), repeat('e', 44), repeat('p', 64), repeat('s', 88),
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
      'dev-199-b', 1, 1, repeat('x', 44), repeat('e', 44), repeat('p', 64), repeat('s', 88),
      v_arr, '[]'::jsonb, NULL
    );
  EXCEPTION WHEN invalid_parameter_value THEN
    v_pub_over100_denied := TRUE;
  END;

  PERFORM public.publish_v2_prekey_bundle(
    'dev-199-b', 1, 1, repeat('x', 44), repeat('e', 44), repeat('p', 64), repeat('s', 88),
    jsonb_build_array(jsonb_build_object('key_id','b1','public_key',repeat('o',44),'signature',repeat('g',88))),
    jsonb_build_array(jsonb_build_object('key_id','p1','public_key',repeat('q',64),'signature',repeat('g',88))),
    jsonb_build_object('key_id','fb2','public_key',repeat('f',44),'signature',repeat('h',88))
  );

  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_recv);
  EXCEPTION WHEN insufficient_privilege THEN
    v_self_claim_denied := TRUE;
  END;
  RESET ROLE;

  -- Klaim sah oleh v_caller atas v_recv (consume via DELETE ... RETURNING)
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  v_claim_res := public.claim_v2_prekey_bundle(v_recv);
  -- Klaim ke perangkat v_caller yang sudah dicabut (harus gagal)
  BEGIN
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_recv, 'role', 'authenticated')::text, TRUE);
    PERFORM public.claim_v2_prekey_bundle(v_caller);
  EXCEPTION WHEN no_data_found OR insufficient_privilege THEN
    v_claim_revoked_denied := TRUE;
  END;
  RESET ROLE;

  SELECT COUNT(*) INTO v_consumed_by_rows FROM public.v2_one_time_prekeys WHERE consumed_by IS NOT NULL;

  -- Simulasi global target RL = 30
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
  RESET ROLE;

  INSERT INTO _probe_199_results VALUES (
    '03_v2_rpcs_hardening_dan_delete_returning',
    CASE WHEN v_assert_null_denied AND v_assert_susp_denied
          AND v_pub_pq_nosig_denied AND v_pub_over100_denied
          AND v_self_claim_denied AND v_claim_revoked_denied
          AND v_claim_res->>'olm_otk' IS NOT NULL
          AND v_consumed_by_rows = 0 AND v_target_rl_denied
         THEN 'PASS' ELSE 'FAIL' END,
    format('a_null=%s a_susp=%s pq_nosig=%s over100=%s self=%s rev=%s consumed_by=%s trl=%s',
           v_assert_null_denied, v_assert_susp_denied, v_pub_pq_nosig_denied, v_pub_over100_denied,
           v_self_claim_denied, v_claim_revoked_denied, v_consumed_by_rows, v_target_rl_denied)
  );

  -- ── 04. bump_group_epoch, upgrade_group_encryption_version, anti-resurrection ─
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_recv, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    PERFORM public.bump_group_epoch(v_room_group_v2);
  EXCEPTION WHEN insufficient_privilege THEN
    v_bump_member_denied := TRUE;
  END;
  RESET ROLE;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  v_bump_ok := ((public.bump_group_epoch(v_room_group_v2)->>'group_epoch')::int = 2);
  v_upg_res := public.upgrade_group_encryption_version(v_room_group_v0);

  INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, is_encrypted, is_deleted, encryption_version)
  VALUES (v_msg_del, v_room_normal, v_caller, '', 'text', FALSE, TRUE, 0);
  BEGIN
    UPDATE public.messages SET is_deleted = FALSE WHERE id = v_msg_del;
  EXCEPTION WHEN insufficient_privilege THEN
    v_resurr_denied := TRUE;
  END;

  BEGIN
    INSERT INTO public.messages (room_id, sender_id, content, msg_type, is_encrypted, encryption_version)
    VALUES (v_room_normal, v_caller, 'x', 'text', TRUE, 3);
  EXCEPTION WHEN check_violation OR insufficient_privilege THEN
    v_enc_ver_denied := TRUE;
  END;
  RESET ROLE;

  INSERT INTO _probe_199_results VALUES (
    '04_bump_upgrade_anti_resurrection_check_range',
    CASE WHEN v_bump_member_denied AND v_bump_ok
          AND (v_upg_res->>'success')::boolean IS TRUE
          AND v_resurr_denied AND v_enc_ver_denied
         THEN 'PASS' ELSE 'FAIL' END,
    format('bump_mem=%s bump_ok=%s upg=%s resurr=%s range=%s',
           v_bump_member_denied, v_bump_ok, v_upg_res->>'encryption_version', v_resurr_denied, v_enc_ver_denied)
  );

  -- ── 05. Grants anon dicabut & DB edge rate limit service_role only ──────────
  SELECT COUNT(*) INTO v_anon_exposed
  FROM information_schema.role_routine_grants
  WHERE grantee = 'anon'
    AND routine_schema = 'public'
    AND routine_name IN (
      'publish_v2_prekey_bundle', 'claim_v2_prekey_bundle', 'get_my_v2_prekey_counts',
      'register_device_v2', 'register_device', 'bump_group_epoch', 'get_user_inbox',
      'upgrade_group_encryption_version', 'revoke_device', 'cleanup_my_duplicate_devices',
      'list_my_devices', 'consume_edge_rate_limit', 'purge_expired_edge_rate_limits'
    );

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    PERFORM public.consume_edge_rate_limit('probe:1', 2, 60);
  EXCEPTION WHEN insufficient_privilege THEN
    v_rl_auth_denied := TRUE;
  END;
  RESET ROLE;

  PERFORM set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, TRUE);
  SET LOCAL ROLE service_role;
  v_rl_ok := public.consume_edge_rate_limit('probe:199', 1, 60);
  v_rl_blocked := public.consume_edge_rate_limit('probe:199', 1, 60);
  UPDATE public.edge_rate_limits SET expires_at = NOW() - INTERVAL '1 minute' WHERE bucket_key = 'probe:199';
  v_rl_purged := public.purge_expired_edge_rate_limits();
  RESET ROLE;

  INSERT INTO _probe_199_results VALUES (
    '05_grants_anon_dan_edge_rate_limit',
    CASE WHEN v_anon_exposed = 0 AND v_rl_auth_denied
          AND v_rl_ok AND NOT v_rl_blocked AND v_rl_purged >= 1
         THEN 'PASS' ELSE 'FAIL' END,
    format('anon_exposed=%s auth_denied=%s ok=%s blocked=%s purged=%s',
           v_anon_exposed, v_rl_auth_denied, v_rl_ok, v_rl_blocked, v_rl_purged)
  );

  -- ── 06. Indeks performa, ekuivalensi get_user_inbox, & EXPLAIN partial index ─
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

  INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, is_encrypted, is_control_event, encryption_version, created_at) VALUES
    (v_msg_norm, v_room_normal, v_recv,   'halo', 'text',   FALSE, FALSE, 0, NOW() - INTERVAL '5 seconds'),
    (v_msg_ctrl, v_room_normal, v_recv,   'ctrl', 'system', TRUE,  TRUE,  0, NOW() - INTERVAL '1 second');

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  v_inbox_json := public.get_user_inbox();
  RESET ROLE;

  SELECT EXISTS (
    SELECT 1 FROM jsonb_array_elements(v_inbox_json) elem
    WHERE elem->>'id' = v_room_normal::text
      AND elem->'lastMessage'->>'id' = v_msg_norm::text
      AND (elem->>'unreadCount')::int = 1
      AND elem ? 'groupEpoch'
      AND elem ? 'encryptionVersion'
  ) INTO v_inbox_keys_ok;

  SET LOCAL enable_seqscan = OFF;
  FOR v_explain_line IN
    EXPLAIN SELECT m.id FROM public.messages m
    WHERE m.room_id = v_room_normal
      AND m.is_deleted = FALSE
      AND m.is_silent_deleted = FALSE
      AND m.is_control_event = FALSE
    ORDER BY m.created_at DESC
    LIMIT 1
  LOOP
    v_explain_text := v_explain_text || v_explain_line || ' | ';
  END LOOP;
  SET LOCAL enable_seqscan = ON;

  INSERT INTO _probe_199_results VALUES (
    '06_indeks_inbox_lateral_dan_explain',
    CASE WHEN v_idx_count = 7 AND v_inbox_keys_ok
          AND v_explain_text ILIKE '%idx_messages_room_non_control_created%'
         THEN 'PASS' ELSE 'FAIL' END,
    format('idx=%s/7 inbox_ok=%s explain=%s', v_idx_count, v_inbox_keys_ok, left(v_explain_text, 180))
  );
END;
$$;

SELECT scenario, status, detail
FROM _probe_199_results
ORDER BY scenario;

ROLLBACK;
