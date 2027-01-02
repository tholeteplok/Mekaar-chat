-- ============================================================================
-- PROBE 206: Verifikasi Migration 206 (Grup Terdampar v2 + Cutoff Retroaktif)
-- ============================================================================
-- PRASYARAT:
--   - Jalankan di Supabase SQL Editor (role postgres / service_role) SESUDAH
--     migrasi 206_downgrade_stranded_group_v2_and_retroactive_cutoff.sql live.
--   - Minimal 3 profil di public.profiles (2 tanpa legal hold aktif).
--     Prasyarat tidak terpenuhi = baris FAIL berlabel, BUKAN PASS skip.
--   - Seluruh mutasi pengujian dibungkus transaksi BEGIN ... ROLLBACK sehingga
--     tidak meninggalkan data uji di database produksi.
-- HASIL DIHARAPKAN:
--   - Seluruh baris kolom `status` bernilai `PASS`.
-- ============================================================================

BEGIN;

CREATE TEMP TABLE _probe_206_results (
  check_name TEXT,
  status TEXT,
  detail TEXT
) ON COMMIT DROP;

-- 01: invarian live sesudah migrasi: tidak ada grup v2 terdampar tanpa pesan v2.
INSERT INTO _probe_206_results (check_name, status, detail)
SELECT
  '01_stranded_group_v2_without_v2_msgs',
  CASE WHEN COUNT(*) = 0 THEN 'PASS' ELSE 'FAIL' END,
  'stranded=' || COUNT(*)::text
FROM public.chat_rooms cr
WHERE cr.room_type = 'group'
  AND COALESCE(cr.encryption_version, 0) >= 2
  AND NOT EXISTS (
    SELECT 1 FROM public.messages m
    WHERE m.room_id = cr.id
      AND COALESCE(m.encryption_version, 0) >= 2
  );

-- 02: RPC ada tepat satu, SECURITY DEFINER.
INSERT INTO _probe_206_results (check_name, status, detail)
SELECT
  '02_rpc_cutoff_exists_secdef',
  CASE WHEN COUNT(*) = 1 AND BOOL_AND(p.prosecdef) THEN 'PASS' ELSE 'FAIL' END,
  'count=' || COUNT(*)::text
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname = 'mark_room_history_cleared_at_cutoff';

-- 03: privilege nyata: anon TIDAK boleh EXECUTE, authenticated boleh.
-- (Memanggil RPC sebagai postgres tidak membuktikan privilege anon.)
INSERT INTO _probe_206_results (check_name, status, detail)
SELECT
  '03_rpc_privilege_anon_denied_authenticated_allowed',
  CASE
    WHEN NOT has_function_privilege(
           'anon',
           'public.mark_room_history_cleared_at_cutoff(uuid, timestamptz)',
           'EXECUTE')
     AND has_function_privilege(
           'authenticated',
           'public.mark_room_history_cleared_at_cutoff(uuid, timestamptz)',
           'EXECUTE')
    THEN 'PASS' ELSE 'FAIL'
  END,
  'anon=' || has_function_privilege(
           'anon',
           'public.mark_room_history_cleared_at_cutoff(uuid, timestamptz)',
           'EXECUTE')::text
  || ',authenticated=' || has_function_privilege(
           'authenticated',
           'public.mark_room_history_cleared_at_cutoff(uuid, timestamptz)',
           'EXECUTE')::text;

DO $$
DECLARE
  v_u1 UUID;
  v_u2 UUID;
  v_u3 UUID;
  v_grp_no_v2 UUID := gen_random_uuid();
  v_grp_with_v2 UUID := gen_random_uuid();
  v_dm UUID := gen_random_uuid();
  v_msg_pre UUID := gen_random_uuid();
  v_msg_post UUID := gen_random_uuid();
  v_msg_backdated UUID := gen_random_uuid();
  v_call_pre UUID := gen_random_uuid();
  v_call_post UUID := gen_random_uuid();
  v_call_backdated UUID := gen_random_uuid();
  v_cutoff TIMESTAMPTZ := clock_timestamp() - interval '1 hour';
  v_newer TIMESTAMPTZ := clock_timestamp() - interval '10 minutes';
  v_future TIMESTAMPTZ := clock_timestamp() + interval '2 days';
  v_res JSONB;
  v_cleared_1 TIMESTAMPTZ;
  v_cleared_2 TIMESTAMPTZ;
  v_ver_no_v2 INT;
  v_ver_with_v2 INT;
  v_ver_no_v2_replay INT;
  v_ver_with_v2_replay INT;
  v_hidden BOOLEAN;
  v_hidden_post BOOLEAN;
  v_marker TIMESTAMPTZ;
  v_blocked BOOLEAN;
  rec RECORD;
  v_has_v2 BOOLEAN;
BEGIN
  SELECT id INTO v_u1
  FROM public.profiles
  WHERE COALESCE(legal_hold_active, FALSE) = FALSE
  ORDER BY id
  LIMIT 1;

  SELECT id INTO v_u2
  FROM public.profiles
  WHERE id <> v_u1
    AND COALESCE(legal_hold_active, FALSE) = FALSE
  ORDER BY id
  LIMIT 1;

  SELECT id INTO v_u3
  FROM public.profiles
  WHERE id NOT IN (v_u1, v_u2)
  ORDER BY id
  LIMIT 1;

  IF v_u1 IS NULL OR v_u2 IS NULL OR v_u3 IS NULL THEN
    INSERT INTO _probe_206_results VALUES
      ('04_downgrade_group_no_v2_msgs', 'FAIL', 'prasyarat: butuh 3 profil (2 tanpa legal hold)'),
      ('05_keep_group_with_v2_msgs', 'FAIL', 'prasyarat: butuh 3 profil (2 tanpa legal hold)'),
      ('06_downgrade_idempotent_replay', 'FAIL', 'prasyarat: butuh 3 profil (2 tanpa legal hold)'),
      ('07_rpc_rejects_no_auth', 'FAIL', 'prasyarat: butuh 3 profil (2 tanpa legal hold)'),
      ('08_rpc_rejects_non_participant', 'FAIL', 'prasyarat: butuh 3 profil (2 tanpa legal hold)'),
      ('09_rpc_held_no_hide_no_marker', 'FAIL', 'prasyarat: butuh 3 profil (2 tanpa legal hold)'),
      ('10_rpc_cutoff_hides_only_pre_cutoff_msgs', 'FAIL', 'prasyarat: butuh 3 profil (2 tanpa legal hold)'),
      ('11_rpc_cutoff_hides_only_pre_cutoff_calls', 'FAIL', 'prasyarat: butuh 3 profil (2 tanpa legal hold)'),
      ('12_rpc_cutoff_idempotent', 'FAIL', 'prasyarat: butuh 3 profil (2 tanpa legal hold)'),
      ('13_rpc_early_return_hides_backdated', 'FAIL', 'prasyarat: butuh 3 profil (2 tanpa legal hold)'),
      ('14_rpc_cutoff_monotonic_no_regress', 'FAIL', 'prasyarat: butuh 3 profil (2 tanpa legal hold)'),
      ('15_rpc_future_cutoff_clamped', 'FAIL', 'prasyarat: butuh 3 profil (2 tanpa legal hold)');
    RETURN;
  END IF;

  INSERT INTO public.chat_rooms (id, room_type, encryption_version)
  VALUES
    (v_grp_no_v2, 'group', 2),
    (v_grp_with_v2, 'group', 2);

  INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, is_encrypted, encryption_version)
  VALUES (gen_random_uuid(), v_grp_with_v2, v_u1, '{}', 'text', true, 2);

  FOR rec IN
    SELECT id FROM public.chat_rooms
    WHERE id IN (v_grp_no_v2, v_grp_with_v2)
      AND room_type = 'group'
      AND COALESCE(encryption_version, 0) >= 2
    ORDER BY id ASC
    FOR UPDATE
  LOOP
    SELECT EXISTS (
      SELECT 1 FROM public.messages m
      WHERE m.room_id = rec.id AND COALESCE(m.encryption_version, 0) >= 2
    ) INTO v_has_v2;
    IF NOT v_has_v2 THEN
      UPDATE public.chat_rooms SET encryption_version = 1 WHERE id = rec.id;
    END IF;
  END LOOP;

  SELECT encryption_version INTO v_ver_no_v2
  FROM public.chat_rooms WHERE id = v_grp_no_v2;
  SELECT encryption_version INTO v_ver_with_v2
  FROM public.chat_rooms WHERE id = v_grp_with_v2;

  INSERT INTO _probe_206_results VALUES (
    '04_downgrade_group_no_v2_msgs',
    CASE WHEN v_ver_no_v2 = 1 THEN 'PASS' ELSE 'FAIL' END,
    'version=' || COALESCE(v_ver_no_v2::text, 'null')
  );
  INSERT INTO _probe_206_results VALUES (
    '05_keep_group_with_v2_msgs',
    CASE WHEN v_ver_with_v2 = 2 THEN 'PASS' ELSE 'FAIL' END,
    'version=' || COALESCE(v_ver_with_v2::text, 'null')
  );

  FOR rec IN
    SELECT id FROM public.chat_rooms
    WHERE id IN (v_grp_no_v2, v_grp_with_v2)
      AND room_type = 'group'
      AND COALESCE(encryption_version, 0) >= 2
    ORDER BY id ASC
    FOR UPDATE
  LOOP
    SELECT EXISTS (
      SELECT 1 FROM public.messages m
      WHERE m.room_id = rec.id AND COALESCE(m.encryption_version, 0) >= 2
    ) INTO v_has_v2;
    IF NOT v_has_v2 THEN
      UPDATE public.chat_rooms SET encryption_version = 1 WHERE id = rec.id;
    END IF;
  END LOOP;

  SELECT encryption_version INTO v_ver_no_v2_replay
  FROM public.chat_rooms WHERE id = v_grp_no_v2;
  SELECT encryption_version INTO v_ver_with_v2_replay
  FROM public.chat_rooms WHERE id = v_grp_with_v2;

  INSERT INTO _probe_206_results VALUES (
    '06_downgrade_idempotent_replay',
    CASE WHEN v_ver_no_v2_replay = 1 AND v_ver_with_v2_replay = 2
      THEN 'PASS' ELSE 'FAIL' END,
    'no_v2=' || COALESCE(v_ver_no_v2_replay::text, 'null')
      || ',with_v2=' || COALESCE(v_ver_with_v2_replay::text, 'null')
  );

  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', 'anon', true);
  v_blocked := FALSE;
  BEGIN
    PERFORM public.mark_room_history_cleared_at_cutoff(v_grp_no_v2, v_cutoff);
  EXCEPTION WHEN OTHERS THEN
    v_blocked := TRUE;
  END;
  INSERT INTO _probe_206_results VALUES (
    '07_rpc_rejects_no_auth',
    CASE WHEN v_blocked THEN 'PASS' ELSE 'FAIL' END,
    CASE WHEN v_blocked THEN 'rejected' ELSE 'allowed' END
  );

  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);

  INSERT INTO public.chat_rooms (id, room_type, encryption_version)
  VALUES (v_dm, 'normal', 1);
  INSERT INTO public.room_participants (room_id, profile_id, history_cleared_at)
  VALUES (v_dm, v_u1, NULL), (v_dm, v_u2, NULL);
  INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, is_encrypted, created_at)
  VALUES
    (v_msg_pre, v_dm, v_u2, 'pre', 'text', false, v_cutoff - interval '5 minutes'),
    (v_msg_post, v_dm, v_u2, 'post', 'text', false, v_cutoff + interval '5 minutes');
  INSERT INTO public.calls (id, room_id, caller_id, receiver_id, call_type, status, created_at)
  VALUES
    (v_call_pre, v_dm, v_u2, v_u1, 'voice', 'ended', v_cutoff - interval '5 minutes'),
    (v_call_post, v_dm, v_u2, v_u1, 'voice', 'ended', v_cutoff + interval '5 minutes');

  PERFORM set_config('request.jwt.claim.sub', v_u3::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  v_blocked := FALSE;
  BEGIN
    PERFORM public.mark_room_history_cleared_at_cutoff(v_dm, v_cutoff);
  EXCEPTION WHEN OTHERS THEN
    v_blocked := TRUE;
  END;
  INSERT INTO _probe_206_results VALUES (
    '08_rpc_rejects_non_participant',
    CASE WHEN v_blocked THEN 'PASS' ELSE 'FAIL' END,
    CASE WHEN v_blocked THEN 'rejected' ELSE 'allowed' END
  );

  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
  UPDATE public.profiles SET legal_hold_active = TRUE WHERE id = v_u2;

  PERFORM set_config('request.jwt.claim.sub', v_u1::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  v_res := public.mark_room_history_cleared_at_cutoff(v_dm, v_cutoff);
  SELECT history_cleared_at INTO v_marker
  FROM public.room_participants
  WHERE room_id = v_dm AND profile_id = v_u1;
  SELECT EXISTS (
    SELECT 1 FROM public.hidden_messages
    WHERE profile_id = v_u1 AND message_id IN (v_msg_pre, v_msg_post)
  ) OR EXISTS (
    SELECT 1 FROM public.hidden_calls
    WHERE profile_id = v_u1 AND call_id IN (v_call_pre, v_call_post)
  ) INTO v_hidden;
  INSERT INTO _probe_206_results VALUES (
    '09_rpc_held_no_hide_no_marker',
    CASE WHEN v_res->>'status' = 'held'
          AND v_marker IS NULL
          AND NOT v_hidden
      THEN 'PASS' ELSE 'FAIL' END,
    'res=' || v_res::text
      || ',marker=' || COALESCE(v_marker::text, 'null')
      || ',any_hidden=' || v_hidden::text
  );

  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
  UPDATE public.profiles SET legal_hold_active = FALSE WHERE id = v_u2;

  PERFORM set_config('request.jwt.claim.sub', v_u1::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  v_res := public.mark_room_history_cleared_at_cutoff(v_dm, v_cutoff);
  v_cleared_1 := (v_res->>'cleared_at')::timestamptz;

  SELECT EXISTS (SELECT 1 FROM public.hidden_messages
                 WHERE profile_id = v_u1 AND message_id = v_msg_pre) INTO v_hidden;
  SELECT EXISTS (SELECT 1 FROM public.hidden_messages
                 WHERE profile_id = v_u1 AND message_id = v_msg_post) INTO v_hidden_post;
  INSERT INTO _probe_206_results VALUES (
    '10_rpc_cutoff_hides_only_pre_cutoff_msgs',
    CASE WHEN v_res->>'status' = 'cleared' AND v_hidden AND NOT v_hidden_post
      THEN 'PASS' ELSE 'FAIL' END,
    'pre=' || v_hidden::text || ',post=' || v_hidden_post::text
  );

  SELECT EXISTS (SELECT 1 FROM public.hidden_calls
                 WHERE profile_id = v_u1 AND call_id = v_call_pre) INTO v_hidden;
  SELECT EXISTS (SELECT 1 FROM public.hidden_calls
                 WHERE profile_id = v_u1 AND call_id = v_call_post) INTO v_hidden_post;
  INSERT INTO _probe_206_results VALUES (
    '11_rpc_cutoff_hides_only_pre_cutoff_calls',
    CASE WHEN v_hidden AND NOT v_hidden_post THEN 'PASS' ELSE 'FAIL' END,
    'pre=' || v_hidden::text || ',post=' || v_hidden_post::text
  );

  v_res := public.mark_room_history_cleared_at_cutoff(v_dm, v_cutoff);
  v_cleared_2 := (v_res->>'cleared_at')::timestamptz;
  INSERT INTO _probe_206_results VALUES (
    '12_rpc_cutoff_idempotent',
    CASE WHEN v_cleared_1 IS NOT NULL AND v_cleared_1 = v_cleared_2
      THEN 'PASS' ELSE 'FAIL' END,
    'c1=' || COALESCE(v_cleared_1::text, 'null')
      || ',c2=' || COALESCE(v_cleared_2::text, 'null')
  );

  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
  INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, is_encrypted, created_at)
  VALUES (v_msg_backdated, v_dm, v_u2, 'backdated', 'text', false,
          v_cutoff - interval '1 minute');
  INSERT INTO public.calls (id, room_id, caller_id, receiver_id, call_type, status, created_at)
  VALUES (v_call_backdated, v_dm, v_u2, v_u1, 'voice', 'ended',
          v_cutoff - interval '1 minute');

  PERFORM set_config('request.jwt.claim.sub', v_u1::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  v_res := public.mark_room_history_cleared_at_cutoff(v_dm, v_cutoff);
  SELECT EXISTS (SELECT 1 FROM public.hidden_messages
                 WHERE profile_id = v_u1 AND message_id = v_msg_backdated)
     AND EXISTS (SELECT 1 FROM public.hidden_calls
                 WHERE profile_id = v_u1 AND call_id = v_call_backdated)
  INTO v_hidden;
  SELECT EXISTS (SELECT 1 FROM public.hidden_messages
                 WHERE profile_id = v_u1 AND message_id = v_msg_post)
      OR EXISTS (SELECT 1 FROM public.hidden_calls
                 WHERE profile_id = v_u1 AND call_id = v_call_post)
  INTO v_hidden_post;
  INSERT INTO _probe_206_results VALUES (
    '13_rpc_early_return_hides_backdated',
    CASE WHEN v_res->>'status' = 'cleared' AND v_hidden AND NOT v_hidden_post
      THEN 'PASS' ELSE 'FAIL' END,
    'backdated_hidden=' || v_hidden::text
      || ',post_hidden=' || v_hidden_post::text
  );

  v_res := public.mark_room_history_cleared_at_cutoff(v_dm, v_newer);
  v_cleared_1 := (v_res->>'cleared_at')::timestamptz;
  v_res := public.mark_room_history_cleared_at_cutoff(v_dm, v_cutoff);
  v_cleared_2 := (v_res->>'cleared_at')::timestamptz;
  INSERT INTO _probe_206_results VALUES (
    '14_rpc_cutoff_monotonic_no_regress',
    CASE WHEN v_cleared_1 IS NOT NULL AND v_cleared_2 >= v_cleared_1
      THEN 'PASS' ELSE 'FAIL' END,
    'newer=' || COALESCE(v_cleared_1::text, 'null')
      || ',older=' || COALESCE(v_cleared_2::text, 'null')
  );

  v_res := public.mark_room_history_cleared_at_cutoff(v_dm, v_future);
  v_cleared_1 := (v_res->>'cleared_at')::timestamptz;
  INSERT INTO _probe_206_results VALUES (
    '15_rpc_future_cutoff_clamped',
    CASE WHEN v_cleared_1 IS NOT NULL AND v_cleared_1 <= clock_timestamp()
      THEN 'PASS' ELSE 'FAIL' END,
    'clamped=' || COALESCE(v_cleared_1::text, 'null')
  );
END;
$$;

SELECT check_name, status, detail FROM _probe_206_results ORDER BY check_name;

ROLLBACK;
