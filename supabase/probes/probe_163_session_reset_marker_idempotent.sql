-- ============================================================================
-- Probe SQL 163: Verifikasi RPC Penanda Reset Idempotent (mark_room_history_cleared_for_reset)
-- ============================================================================
-- Prasyarat:
--   1. Migrasi 163_session_reset_marker_idempotent.sql sudah diterapkan.
--   2. Dijalankan di Supabase SQL Editor oleh mika sebagai postgres / service_role.
--   3. Membungkus seluruh pengujian dalam BEGIN ... ROLLBACK agar idempoten
--      dan tidak meninggalkan data uji.
--
-- Hasil Diharapkan (seluruh 8 baris bernilai PASS):
--   - other_participant_legal_hold_returns_held_no_markers : PASS
--   - self_legal_hold_returns_held_no_markers              : PASS
--   - normal_room_returns_cleared_with_server_ts_3_markers : PASS
--   - anon_denied_and_old_signature_absent                 : PASS
--   - non_participant_denied                               : PASS
--   - null_reset_started_at_denied                         : PASS
--   - repeat_same_started_at_does_not_shift_marker         : PASS
--   - new_reset_started_at_shifts_marker                   : PASS
-- ============================================================================

BEGIN;

CREATE TEMP TABLE _probe_results (
  skenario TEXT NOT NULL,
  hasil TEXT NOT NULL,
  detail TEXT NOT NULL
);

DO $$
DECLARE
  v_caller UUID;
  v_peer_normal UUID;
  v_peer_held UUID;
  v_outsider UUID;
  v_room_normal UUID := gen_random_uuid();
  v_room_other_hold UUID := gen_random_uuid();
  v_room_self_hold UUID := gen_random_uuid();
  v_msg_normal UUID := gen_random_uuid();
  v_call_normal UUID := gen_random_uuid();
  v_msg_held UUID := gen_random_uuid();
  v_call_held UUID := gen_random_uuid();
  v_msg_post UUID := gen_random_uuid();
  v_started_at TIMESTAMPTZ;
  v_new_started_at TIMESTAMPTZ;
  v_res JSONB;
  v_res_repeat JSONB;
  v_res_new JSONB;
  v_cleared_at TIMESTAMPTZ;
  v_first_cleared_at TEXT;
  v_repeat_cleared_at TEXT;
  v_new_cleared_at TEXT;
  v_hidden_msg_cnt INT;
  v_hidden_call_cnt INT;
  v_post_hidden_cnt INT;
  v_denied BOOLEAN;
  v_anon_rpc_priv BOOLEAN;
  v_old_sig REGPROCEDURE;
  v_old_helper REGPROCEDURE;
BEGIN
  SELECT id INTO v_caller FROM public.profiles WHERE COALESCE(legal_hold_active, FALSE) = FALSE LIMIT 1;
  SELECT id INTO v_peer_normal FROM public.profiles WHERE id <> v_caller AND COALESCE(legal_hold_active, FALSE) = FALSE LIMIT 1;
  SELECT id INTO v_outsider FROM public.profiles WHERE id NOT IN (v_caller, v_peer_normal) LIMIT 1;

  IF v_caller IS NULL OR v_peer_normal IS NULL OR v_outsider IS NULL THEN
    INSERT INTO _probe_results VALUES ('prereq_profiles', 'FAIL', 'Minimal 3 profil tersedia di public.profiles');
    RETURN;
  END IF;

  v_peer_held := v_outsider;
  UPDATE public.profiles SET legal_hold_active = TRUE WHERE id = v_peer_held;

  INSERT INTO public.chat_rooms (id, room_type) VALUES
    (v_room_normal, 'normal'),
    (v_room_other_hold, 'normal'),
    (v_room_self_hold, 'normal');

  INSERT INTO public.room_participants (room_id, profile_id) VALUES
    (v_room_normal, v_caller),
    (v_room_normal, v_peer_normal),
    (v_room_other_hold, v_caller),
    (v_room_other_hold, v_peer_held),
    (v_room_self_hold, v_caller),
    (v_room_self_hold, v_peer_normal);

  INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, created_at) VALUES
    (v_msg_normal, v_room_normal, v_peer_normal, 'msg normal', 'text', clock_timestamp() - interval '1 minute'),
    (v_msg_held, v_room_other_hold, v_peer_held, 'msg held', 'text', clock_timestamp() - interval '1 minute');

  INSERT INTO public.calls (id, room_id, caller_id, receiver_id, call_type, status, created_at) VALUES
    (v_call_normal, v_room_normal, v_caller, v_peer_normal, 'voice', 'ended', clock_timestamp() - interval '1 minute'),
    (v_call_held, v_room_other_hold, v_caller, v_peer_held, 'voice', 'ended', clock_timestamp() - interval '1 minute');

  v_started_at := clock_timestamp();
  PERFORM set_config('request.jwt.claim.sub', v_caller::TEXT, TRUE);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', TRUE);

  -- 1. other_participant_legal_hold_returns_held_no_markers
  v_res := public.mark_room_history_cleared_for_reset(v_room_other_hold, v_started_at);
  SELECT COUNT(*) INTO v_hidden_msg_cnt FROM public.hidden_messages WHERE profile_id = v_caller AND message_id = v_msg_held;
  SELECT COUNT(*) INTO v_hidden_call_cnt FROM public.hidden_calls WHERE profile_id = v_caller AND call_id = v_call_held;
  SELECT history_cleared_at INTO v_cleared_at FROM public.room_participants WHERE room_id = v_room_other_hold AND profile_id = v_caller;
  INSERT INTO _probe_results VALUES (
    'other_participant_legal_hold_returns_held_no_markers',
    CASE WHEN (v_res->>'status') = 'held' AND (v_res->>'cleared_at') IS NULL
              AND v_hidden_msg_cnt = 0 AND v_hidden_call_cnt = 0 AND v_cleared_at IS NULL
         THEN 'PASS' ELSE 'FAIL' END,
    'res=' || v_res::TEXT
  );

  -- 2. self_legal_hold_returns_held_no_markers
  PERFORM set_config('request.jwt.claim.role', 'service_role', TRUE);
  UPDATE public.profiles SET legal_hold_active = TRUE WHERE id = v_caller;
  PERFORM set_config('request.jwt.claim.role', 'authenticated', TRUE);
  v_res := public.mark_room_history_cleared_for_reset(v_room_self_hold, v_started_at);
  SELECT history_cleared_at INTO v_cleared_at FROM public.room_participants WHERE room_id = v_room_self_hold AND profile_id = v_caller;
  INSERT INTO _probe_results VALUES (
    'self_legal_hold_returns_held_no_markers',
    CASE WHEN (v_res->>'status') = 'held' AND (v_res->>'cleared_at') IS NULL AND v_cleared_at IS NULL
         THEN 'PASS' ELSE 'FAIL' END,
    'res=' || v_res::TEXT
  );
  PERFORM set_config('request.jwt.claim.role', 'service_role', TRUE);
  UPDATE public.profiles SET legal_hold_active = FALSE WHERE id = v_caller;
  PERFORM set_config('request.jwt.claim.role', 'authenticated', TRUE);

  -- 3. normal_room_returns_cleared_with_server_ts_3_markers
  v_res := public.mark_room_history_cleared_for_reset(v_room_normal, v_started_at);
  v_first_cleared_at := v_res->>'cleared_at';
  SELECT history_cleared_at INTO v_cleared_at FROM public.room_participants WHERE room_id = v_room_normal AND profile_id = v_caller;
  SELECT COUNT(*) INTO v_hidden_msg_cnt FROM public.hidden_messages WHERE profile_id = v_caller AND message_id = v_msg_normal;
  SELECT COUNT(*) INTO v_hidden_call_cnt FROM public.hidden_calls WHERE profile_id = v_caller AND call_id = v_call_normal;
  INSERT INTO _probe_results VALUES (
    'normal_room_returns_cleared_with_server_ts_3_markers',
    CASE WHEN (v_res->>'status') = 'cleared'
              AND v_first_cleared_at IS NOT NULL
              AND v_cleared_at IS NOT NULL
              AND v_hidden_msg_cnt = 1
              AND v_hidden_call_cnt = 1
         THEN 'PASS' ELSE 'FAIL' END,
    'cleared_at=' || COALESCE(v_first_cleared_at, 'null')
  );

  -- 4. anon_denied_and_old_signature_absent
  v_anon_rpc_priv := has_function_privilege('anon', 'public.mark_room_history_cleared_for_reset(uuid, timestamptz)', 'EXECUTE');
  v_old_sig := to_regprocedure('public.mark_room_history_cleared_for_reset(uuid)');
  v_old_helper := to_regprocedure('public._is_room_under_legal_hold(uuid)');
  v_denied := FALSE;
  PERFORM set_config('request.jwt.claim.sub', '', TRUE);
  PERFORM set_config('request.jwt.claim.role', 'anon', TRUE);
  BEGIN
    PERFORM public.mark_room_history_cleared_for_reset(v_room_normal, v_started_at);
  EXCEPTION WHEN OTHERS THEN
    v_denied := TRUE;
  END;
  INSERT INTO _probe_results VALUES (
    'anon_denied_and_old_signature_absent',
    CASE WHEN v_denied AND NOT v_anon_rpc_priv AND v_old_sig IS NULL AND v_old_helper IS NULL
         THEN 'PASS' ELSE 'FAIL' END,
    'denied=' || v_denied || ',anon_priv=' || v_anon_rpc_priv || ',old_sig=' || COALESCE(v_old_sig::TEXT, 'null') || ',old_helper=' || COALESCE(v_old_helper::TEXT, 'null')
  );

  -- 5. non_participant_denied
  v_denied := FALSE;
  PERFORM set_config('request.jwt.claim.sub', v_outsider::TEXT, TRUE);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', TRUE);
  BEGIN
    PERFORM public.mark_room_history_cleared_for_reset(v_room_normal, v_started_at);
  EXCEPTION WHEN OTHERS THEN
    v_denied := TRUE;
  END;
  INSERT INTO _probe_results VALUES (
    'non_participant_denied',
    CASE WHEN v_denied THEN 'PASS' ELSE 'FAIL' END,
    'outsider_rejected=' || v_denied
  );

  -- 6. null_reset_started_at_denied
  v_denied := FALSE;
  PERFORM set_config('request.jwt.claim.sub', v_caller::TEXT, TRUE);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', TRUE);
  BEGIN
    PERFORM public.mark_room_history_cleared_for_reset(v_room_normal, NULL);
  EXCEPTION WHEN OTHERS THEN
    v_denied := TRUE;
  END;
  INSERT INTO _probe_results VALUES (
    'null_reset_started_at_denied',
    CASE WHEN v_denied THEN 'PASS' ELSE 'FAIL' END,
    'null_rejected=' || v_denied
  );

  -- 7. repeat_same_started_at_does_not_shift_marker
  PERFORM pg_sleep(0.02);
  INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, created_at)
  VALUES (v_msg_post, v_room_normal, v_peer_normal, 'msg post marker', 'text', clock_timestamp());

  v_res_repeat := public.mark_room_history_cleared_for_reset(v_room_normal, v_started_at);
  v_repeat_cleared_at := v_res_repeat->>'cleared_at';
  SELECT COUNT(*) INTO v_post_hidden_cnt FROM public.hidden_messages WHERE profile_id = v_caller AND message_id = v_msg_post;
  INSERT INTO _probe_results VALUES (
    'repeat_same_started_at_does_not_shift_marker',
    CASE WHEN (v_res_repeat->>'status') = 'cleared'
              AND v_repeat_cleared_at = v_first_cleared_at
              AND v_post_hidden_cnt = 0
         THEN 'PASS' ELSE 'FAIL' END,
    'first=' || COALESCE(v_first_cleared_at, 'null') || ',repeat=' || COALESCE(v_repeat_cleared_at, 'null') || ',post_hidden=' || v_post_hidden_cnt
  );

  -- 8. new_reset_started_at_shifts_marker
  PERFORM pg_sleep(0.02);
  v_new_started_at := clock_timestamp();
  v_res_new := public.mark_room_history_cleared_for_reset(v_room_normal, v_new_started_at);
  v_new_cleared_at := v_res_new->>'cleared_at';
  SELECT COUNT(*) INTO v_post_hidden_cnt FROM public.hidden_messages WHERE profile_id = v_caller AND message_id = v_msg_post;
  INSERT INTO _probe_results VALUES (
    'new_reset_started_at_shifts_marker',
    CASE WHEN (v_res_new->>'status') = 'cleared'
              AND v_new_cleared_at IS NOT NULL
              AND v_new_cleared_at::TIMESTAMPTZ > v_first_cleared_at::TIMESTAMPTZ
              AND v_post_hidden_cnt = 1
         THEN 'PASS' ELSE 'FAIL' END,
    'new=' || COALESCE(v_new_cleared_at, 'null') || ',post_hidden=' || v_post_hidden_cnt
  );
END $$;

SELECT * FROM _probe_results;

ROLLBACK;
