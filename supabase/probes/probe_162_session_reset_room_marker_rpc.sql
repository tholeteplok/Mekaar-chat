-- ============================================================================
-- Probe SQL 162: Verifikasi RPC Penanda Reset Transaksional (mark_room_history_cleared_for_reset)
-- ============================================================================
-- Prasyarat:
--   1. Migrasi 162_session_reset_room_marker_rpc.sql sudah diterapkan.
--   2. Dijalankan di Supabase SQL Editor sebagai postgres / service_role.
--   3. Membungkus seluruh pengujian dalam BEGIN ... ROLLBACK agar idempoten
--      dan tidak meninggalkan data uji.
--
-- Hasil Diharapkan (seluruh baris bernilai PASS):
--   - other_participant_legal_hold_returns_held_no_markers : PASS
--   - self_legal_hold_returns_held_no_markers              : PASS
--   - normal_room_returns_cleared_with_server_ts_3_markers : PASS
--   - anon_denied_and_helper_revoked_from_public_anon_auth : PASS
--   - non_participant_denied                               : PASS
--   - idempotent_repeat_call_succeeds                      : PASS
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
  v_res JSONB;
  v_res_repeat JSONB;
  v_cleared_at TIMESTAMPTZ;
  v_hidden_msg_cnt INT;
  v_hidden_call_cnt INT;
  v_denied BOOLEAN;
  v_helper_privs INT;
  v_anon_rpc_priv BOOLEAN;
BEGIN
  SELECT id INTO v_caller FROM public.profiles WHERE COALESCE(legal_hold_active, FALSE) = FALSE LIMIT 1;
  SELECT id INTO v_peer_normal FROM public.profiles WHERE id <> v_caller AND COALESCE(legal_hold_active, FALSE) = FALSE LIMIT 1;
  SELECT id INTO v_outsider FROM public.profiles WHERE id NOT IN (v_caller, v_peer_normal) LIMIT 1;

  IF v_caller IS NULL OR v_peer_normal IS NULL OR v_outsider IS NULL THEN
    INSERT INTO _probe_results VALUES ('prereq_profiles', 'FAIL', 'Minimal 3 profil tersedia di public.profiles');
    RETURN;
  END IF;

  -- Siapkan peer ber-hold sementara (akan di-ROLLBACK)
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

  -- Set konteks authenticated sebagai v_caller
  PERFORM set_config('request.jwt.claim.sub', v_caller::TEXT, TRUE);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', TRUE);

  -- 1. Room ber-hold peserta lain -> status='held', tanpa penanda tertulis
  v_res := public.mark_room_history_cleared_for_reset(v_room_other_hold);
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

  -- 2. Hold diri sendiri -> status='held', tanpa penanda tertulis
  UPDATE public.profiles SET legal_hold_active = TRUE WHERE id = v_caller;
  v_res := public.mark_room_history_cleared_for_reset(v_room_self_hold);
  SELECT history_cleared_at INTO v_cleared_at FROM public.room_participants WHERE room_id = v_room_self_hold AND profile_id = v_caller;
  INSERT INTO _probe_results VALUES (
    'self_legal_hold_returns_held_no_markers',
    CASE WHEN (v_res->>'status') = 'held' AND (v_res->>'cleared_at') IS NULL AND v_cleared_at IS NULL
         THEN 'PASS' ELSE 'FAIL' END,
    'res=' || v_res::TEXT
  );
  UPDATE public.profiles SET legal_hold_active = FALSE WHERE id = v_caller;

  -- 3. Room biasa -> status='cleared', 3 penanda tertulis & waktu server terisi
  v_res := public.mark_room_history_cleared_for_reset(v_room_normal);
  SELECT history_cleared_at INTO v_cleared_at FROM public.room_participants WHERE room_id = v_room_normal AND profile_id = v_caller;
  SELECT COUNT(*) INTO v_hidden_msg_cnt FROM public.hidden_messages WHERE profile_id = v_caller AND message_id = v_msg_normal;
  SELECT COUNT(*) INTO v_hidden_call_cnt FROM public.hidden_calls WHERE profile_id = v_caller AND call_id = v_call_normal;
  INSERT INTO _probe_results VALUES (
    'normal_room_returns_cleared_with_server_ts_3_markers',
    CASE WHEN (v_res->>'status') = 'cleared'
              AND (v_res->>'cleared_at') IS NOT NULL
              AND v_cleared_at IS NOT NULL
              AND v_hidden_msg_cnt = 1
              AND v_hidden_call_cnt = 1
         THEN 'PASS' ELSE 'FAIL' END,
    'cleared_at=' || COALESCE(v_cleared_at::TEXT, 'null') || ',hm=' || v_hidden_msg_cnt || ',hc=' || v_hidden_call_cnt
  );

  -- 4. Anon ditolak + fungsi pembantu direvoke dari PUBLIC, anon, authenticated
  SELECT COUNT(*) INTO v_helper_privs
  FROM information_schema.routine_privileges
  WHERE routine_schema = 'public'
    AND routine_name = '_is_room_under_legal_hold'
    AND grantee IN ('PUBLIC', 'anon', 'authenticated');

  v_anon_rpc_priv := has_function_privilege('anon', 'public.mark_room_history_cleared_for_reset(uuid)', 'EXECUTE');

  v_denied := FALSE;
  PERFORM set_config('request.jwt.claim.sub', '', TRUE);
  PERFORM set_config('request.jwt.claim.role', 'anon', TRUE);
  BEGIN
    PERFORM public.mark_room_history_cleared_for_reset(v_room_normal);
  EXCEPTION WHEN OTHERS THEN
    v_denied := TRUE;
  END;
  INSERT INTO _probe_results VALUES (
    'anon_denied_and_helper_revoked_from_public_anon_auth',
    CASE WHEN v_denied AND NOT v_anon_rpc_priv AND v_helper_privs = 0 THEN 'PASS' ELSE 'FAIL' END,
    'denied=' || v_denied || ',anon_priv=' || v_anon_rpc_priv || ',helper_privs=' || v_helper_privs
  );

  -- 5. Bukan peserta ditolak
  v_denied := FALSE;
  PERFORM set_config('request.jwt.claim.sub', v_outsider::TEXT, TRUE);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', TRUE);
  BEGIN
    PERFORM public.mark_room_history_cleared_for_reset(v_room_normal);
  EXCEPTION WHEN OTHERS THEN
    v_denied := TRUE;
  END;
  INSERT INTO _probe_results VALUES (
    'non_participant_denied',
    CASE WHEN v_denied THEN 'PASS' ELSE 'FAIL' END,
    'outsider_rejected=' || v_denied
  );

  -- 6. Panggilan ulang idempotent
  PERFORM set_config('request.jwt.claim.sub', v_caller::TEXT, TRUE);
  v_res_repeat := public.mark_room_history_cleared_for_reset(v_room_normal);
  INSERT INTO _probe_results VALUES (
    'idempotent_repeat_call_succeeds',
    CASE WHEN (v_res_repeat->>'status') = 'cleared' AND (v_res_repeat->>'cleared_at') IS NOT NULL
         THEN 'PASS' ELSE 'FAIL' END,
    'repeat=' || v_res_repeat::TEXT
  );
END $$;

SELECT * FROM _probe_results;

ROLLBACK;
