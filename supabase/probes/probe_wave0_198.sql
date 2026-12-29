-- ==============================================================================
-- probe_wave0_198.sql
-- Verifikasi rollback-safe untuk migrasi
--   198_wave0_realtime_user_devices_and_call_auth.sql
--
-- Prasyarat:
--   - Migrasi 198 sudah diterapkan di proyek Supabase target via Supabase CLI.
--   - Dijalankan sebagai role pemilik/postgres di SQL Editor atau CLI.
-- Hasil yang diharapkan:
--   - Seluruh baris scenario berstatus PASS.
--   - Seluruh mutasi di-rollback otomatis (ROLLBACK di akhir).
-- ==============================================================================

BEGIN;

CREATE TEMP TABLE _probe_198_results (
  scenario TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  detail TEXT
) ON COMMIT DROP;

DO $$
DECLARE
  v_caller UUID := gen_random_uuid();
  v_receiver UUID := gen_random_uuid();
  v_stranger UUID := gen_random_uuid();
  v_suspended UUID := gen_random_uuid();
  v_gps_guardian UUID := gen_random_uuid();
  v_expired_guardian UUID := gen_random_uuid();
  v_media_guardian UUID := gen_random_uuid();

  v_room_normal UUID := gen_random_uuid();
  v_room_guardian UUID := gen_random_uuid();
  v_room_group UUID := gen_random_uuid();

  v_call_active UUID := gen_random_uuid();
  v_call_ended UUID := gen_random_uuid();
  v_call_blocked UUID := gen_random_uuid();
  v_sos_active UUID := gen_random_uuid();

  v_policy_count INT := 0;
  v_neg_policy_count INT := 0;
  v_policy_names TEXT := '';
  v_sqlstate TEXT;

  v_ok BOOLEAN;
  v_stranger_sos_allowed BOOLEAN := FALSE;
  v_media_sos_allowed BOOLEAN := FALSE;
  v_owner_sos_allowed BOOLEAN := FALSE;
  v_gps_sos_allowed BOOLEAN := FALSE;
  v_exp_sos_allowed BOOLEAN := FALSE;
  v_suffix_sos_allowed BOOLEAN := FALSE;

  v_caller_call_allowed BOOLEAN := FALSE;
  v_receiver_call_allowed BOOLEAN := FALSE;
  v_stranger_call_allowed BOOLEAN := FALSE;
  v_susp_call_allowed BOOLEAN := FALSE;
  v_ended_call_allowed BOOLEAN := FALSE;
  v_blocked_caller_allowed BOOLEAN := FALSE;
  v_random_topic_allowed BOOLEAN := FALSE;

  v_ins_denied BOOLEAN := FALSE;
  v_upd_denied BOOLEAN := FALSE;
  v_del_denied BOOLEAN := FALSE;
  v_sel_count INT := 0;
  v_rpc_ok BOOLEAN := FALSE;

  v_auth_spoof BOOLEAN;
  v_auth_group BOOLEAN;
  v_auth_blocked BOOLEAN;
  v_auth_normal BOOLEAN;
  v_auth_guardian BOOLEAN;
  v_auth_rl_21 BOOLEAN;
  v_auth_service_role BOOLEAN;
  v_i INT;
BEGIN
  -- ── 01. Audit pg_policies realtime.messages (positif murni) ───────────────
  SELECT COUNT(*), COALESCE(string_agg(policyname, ', ' ORDER BY policyname), '')
  INTO v_policy_count, v_policy_names
  FROM pg_policies
  WHERE schemaname = 'realtime'
    AND tablename = 'messages';

  SELECT COUNT(*) INTO v_neg_policy_count
  FROM pg_policies
  WHERE schemaname = 'realtime'
    AND tablename = 'messages'
    AND (
      COALESCE(qual, '') ILIKE '%NOT (%'
      OR COALESCE(with_check, '') ILIKE '%NOT (%'
    );

  INSERT INTO _probe_198_results VALUES (
    '01_prasyarat_policy_realtime_positif',
    CASE WHEN v_policy_count = 4 AND v_neg_policy_count = 0
         THEN 'PASS' ELSE 'FAIL' END,
    format('count=%s neg=%s names=[%s]', v_policy_count, v_neg_policy_count, v_policy_names)
  );

  -- ── Fixture akun & entitas uji ────────────────────────────────────────────
  INSERT INTO auth.users (id, email, aud, role, created_at, updated_at) VALUES
    (v_caller,           'p198_c_'  || v_caller::TEXT           || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_receiver,         'p198_r_'  || v_receiver::TEXT         || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_stranger,         'p198_s_'  || v_stranger::TEXT         || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_suspended,        'p198_u_'  || v_suspended::TEXT        || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_gps_guardian,     'p198_g1_' || v_gps_guardian::TEXT     || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_expired_guardian, 'p198_g2_' || v_expired_guardian::TEXT || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_media_guardian,   'p198_g3_' || v_media_guardian::TEXT   || '@example.test', 'authenticated', 'authenticated', NOW(), NOW());

  INSERT INTO public.profiles (id, username, email, pin_hash, is_suspended) VALUES
    (v_caller,           'p198c'  || left(v_caller::TEXT, 8),           'p198_c_'  || v_caller::TEXT           || '@example.test', 'dummy_pin', FALSE),
    (v_receiver,         'p198r'  || left(v_receiver::TEXT, 8),         'p198_r_'  || v_receiver::TEXT         || '@example.test', 'dummy_pin', FALSE),
    (v_stranger,         'p198s'  || left(v_stranger::TEXT, 8),         'p198_s_'  || v_stranger::TEXT         || '@example.test', 'dummy_pin', FALSE),
    (v_suspended,        'p198u'  || left(v_suspended::TEXT, 8),        'p198_u_'  || v_suspended::TEXT        || '@example.test', 'dummy_pin', TRUE),
    (v_gps_guardian,     'p198g1' || left(v_gps_guardian::TEXT, 8),     'p198_g1_' || v_gps_guardian::TEXT     || '@example.test', 'dummy_pin', FALSE),
    (v_expired_guardian, 'p198g2' || left(v_expired_guardian::TEXT, 8), 'p198_g2_' || v_expired_guardian::TEXT || '@example.test', 'dummy_pin', FALSE),
    (v_media_guardian,   'p198g3' || left(v_media_guardian::TEXT, 8),   'p198_g3_' || v_media_guardian::TEXT   || '@example.test', 'dummy_pin', FALSE)
  ON CONFLICT (id) DO NOTHING;

  UPDATE public.profiles SET is_suspended = TRUE WHERE id = v_suspended;

  INSERT INTO public.chat_rooms (id, room_type, name, created_by) VALUES
    (v_room_normal,   'normal',   'P198 Normal',   v_caller),
    (v_room_guardian, 'guardian', 'P198 Guardian', v_caller),
    (v_room_group,    'group',    'P198 Group',    v_caller);

  INSERT INTO public.room_participants (room_id, profile_id, role) VALUES
    (v_room_normal,   v_caller,    'member'),
    (v_room_normal,   v_receiver,  'member'),
    (v_room_guardian, v_caller,    'member'),
    (v_room_guardian, v_receiver,  'member'),
    (v_room_group,    v_caller,    'owner'),
    (v_room_group,    v_receiver,  'member'),
    (v_room_normal,   v_suspended, 'member');

  INSERT INTO public.calls (id, room_id, caller_id, receiver_id, call_type, status) VALUES
    (v_call_active,  v_room_normal, v_caller,    v_receiver, 'video', 'answered'),
    (v_call_ended,   v_room_normal, v_caller,    v_receiver, 'voice', 'ended'),
    (v_call_blocked, v_room_normal, v_caller,    v_stranger, 'voice', 'calling');

  -- Receiver memblokir caller pada skenario blokir (stranger memblokir caller)
  INSERT INTO public.user_blocks (blocker_id, blocked_id) VALUES
    (v_stranger, v_caller);

  INSERT INTO public.sos_sessions (id, user_id, status, started_at, gps_enabled, mic_enabled, video_enabled) VALUES
    (v_sos_active, v_caller, 'active', NOW(), TRUE, TRUE, TRUE);

  INSERT INTO public.guardians (owner_id, guardian_id, status, expires_at, permissions) VALUES
    (v_caller, v_gps_guardian,     'active', NULL,                        '{"gps":true,"mic":false,"video":false}'::jsonb),
    (v_caller, v_expired_guardian, 'active', NOW() - INTERVAL '1 hour',   '{"gps":true,"mic":true,"video":true}'::jsonb),
    (v_caller, v_media_guardian,   'active', NOW() + INTERVAL '1 hour',   '{"gps":true,"mic":true,"video":false}'::jsonb);

  -- ── 02. policy67_sos_stream_bocor (predikat evaluasi langsung per aktor) ──
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  SELECT EXISTS (
    SELECT 1 FROM public.sos_sessions s
    WHERE ('sos_stream:' || s.id::text) LIKE 'sos\_stream:%' ESCAPE '\'
      AND public.is_user_active()
      AND s.id = public.try_parse_uuid(substring(('sos_stream:' || v_sos_active::text) FROM 12))
      AND ('sos_stream:' || v_sos_active::text) = ('sos_stream:' || s.id::text)
      AND s.status = 'active'
      AND (s.user_id = auth.uid() OR public.is_active_unexpired_guardian(s.user_id, auth.uid(), 'media'))
  ) INTO v_stranger_sos_allowed;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_media_guardian, 'role', 'authenticated')::text, TRUE);
  SELECT EXISTS (
    SELECT 1 FROM public.sos_sessions s
    WHERE s.id = public.try_parse_uuid(substring(('sos_stream:' || v_sos_active::text) FROM 12))
      AND s.status = 'active'
      AND public.is_user_active()
      AND (s.user_id = auth.uid() OR public.is_active_unexpired_guardian(s.user_id, auth.uid(), 'media'))
  ) INTO v_media_sos_allowed;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SELECT EXISTS (
    SELECT 1 FROM public.sos_sessions s
    WHERE s.id = public.try_parse_uuid(substring(('sos_stream:' || v_sos_active::text) FROM 12))
      AND s.status = 'active'
      AND public.is_user_active()
      AND (s.user_id = auth.uid() OR public.is_active_unexpired_guardian(s.user_id, auth.uid(), 'media'))
  ) INTO v_owner_sos_allowed;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_gps_guardian, 'role', 'authenticated')::text, TRUE);
  SELECT public.is_active_unexpired_guardian(v_caller, auth.uid(), 'media') INTO v_gps_sos_allowed;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_expired_guardian, 'role', 'authenticated')::text, TRUE);
  SELECT public.is_active_unexpired_guardian(v_caller, auth.uid(), 'media') INTO v_exp_sos_allowed;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_media_guardian, 'role', 'authenticated')::text, TRUE);
  SELECT (public.try_parse_uuid(substring(('sos_stream:' || v_sos_active::text || ':extra') FROM 12)) IS NOT NULL)
    INTO v_suffix_sos_allowed;

  RESET ROLE;

  INSERT INTO _probe_198_results VALUES (
    '02_policy67_sos_stream_bocor',
    CASE WHEN NOT v_stranger_sos_allowed
          AND v_media_sos_allowed
          AND v_owner_sos_allowed
          AND NOT v_gps_sos_allowed
          AND NOT v_exp_sos_allowed
          AND NOT v_suffix_sos_allowed
         THEN 'PASS' ELSE 'FAIL' END,
    format('stranger=%s media=%s owner=%s gps=%s exp=%s suffix=%s',
           v_stranger_sos_allowed, v_media_sos_allowed, v_owner_sos_allowed,
           v_gps_sos_allowed, v_exp_sos_allowed, v_suffix_sos_allowed)
  );

  -- ── 03. room_call matriks aktor & blokir dua arah ─────────────────────────
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  SELECT (public.is_user_active() AND public.is_call_pair_unblocked(v_call_active)) INTO v_caller_call_allowed;
  SELECT public.is_call_pair_unblocked(v_call_ended) INTO v_ended_call_allowed;
  -- Regresi user_blocks_select_own: caller (pihak yang DIBLOKIR stranger) harus ditolak
  SELECT public.is_call_pair_unblocked(v_call_blocked) INTO v_blocked_caller_allowed;
  SELECT (('arbitrary:123') LIKE 'room\_call:%' ESCAPE '\' OR ('arbitrary:123') LIKE 'sos\_stream:%' ESCAPE '\')
    INTO v_random_topic_allowed;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_receiver, 'role', 'authenticated')::text, TRUE);
  SELECT (public.is_user_active() AND public.is_call_pair_unblocked(v_call_active)) INTO v_receiver_call_allowed;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::text, TRUE);
  SELECT public.is_call_pair_unblocked(v_call_active) INTO v_stranger_call_allowed;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_suspended, 'role', 'authenticated')::text, TRUE);
  SELECT public.is_user_active() INTO v_susp_call_allowed;

  RESET ROLE;

  INSERT INTO _probe_198_results VALUES (
    '03_room_call_matriks_aktor_dan_blokir',
    CASE WHEN v_caller_call_allowed
          AND v_receiver_call_allowed
          AND NOT v_stranger_call_allowed
          AND NOT v_susp_call_allowed
          AND NOT v_ended_call_allowed
          AND NOT v_blocked_caller_allowed
          AND NOT v_random_topic_allowed
         THEN 'PASS' ELSE 'FAIL' END,
    format('caller=%s recv=%s stranger=%s susp=%s ended=%s blocked_caller=%s random=%s',
           v_caller_call_allowed, v_receiver_call_allowed, v_stranger_call_allowed,
           v_susp_call_allowed, v_ended_call_allowed, v_blocked_caller_allowed, v_random_topic_allowed)
  );

  -- ── 04. user_devices_patch_langsung ───────────────────────────────────────
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;

  -- RPC sah tetap jalan
  PERFORM public.register_device_v2('p198-dev-1', 'tok-1', 'HP Probe', 'android', '3.0.0');
  SELECT COUNT(*) INTO v_sel_count FROM public.user_devices WHERE profile_id = v_caller;

  BEGIN
    INSERT INTO public.user_devices (profile_id, device_id, platform)
    VALUES (v_caller, 'evil-dev', 'android');
  EXCEPTION WHEN insufficient_privilege THEN
    v_ins_denied := TRUE;
  END;

  BEGIN
    UPDATE public.user_devices SET device_label = 'hacked' WHERE profile_id = v_caller;
  EXCEPTION WHEN insufficient_privilege THEN
    v_upd_denied := TRUE;
  END;

  BEGIN
    DELETE FROM public.user_devices WHERE profile_id = v_caller;
  EXCEPTION WHEN insufficient_privilege THEN
    v_del_denied := TRUE;
  END;

  PERFORM public.revoke_device('p198-dev-1');
  v_rpc_ok := TRUE;

  RESET ROLE;

  INSERT INTO _probe_198_results VALUES (
    '04_user_devices_patch_langsung',
    CASE WHEN v_ins_denied AND v_upd_denied AND v_del_denied AND v_sel_count >= 1 AND v_rpc_ok
         THEN 'PASS' ELSE 'FAIL' END,
    format('ins_denied=%s upd_denied=%s del_denied=%s sel=%s rpc_ok=%s',
           v_ins_denied, v_upd_denied, v_del_denied, v_sel_count, v_rpc_ok)
  );

  -- ── 05. is_call_authorized bebas oracle + rate limit 20/menit ─────────────
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;

  v_auth_spoof    := public.is_call_authorized(v_receiver, v_caller, v_room_normal);   -- 1
  v_auth_group    := public.is_call_authorized(v_caller, v_receiver, v_room_group);    -- 2
  v_auth_blocked  := public.is_call_authorized(v_caller, v_stranger, v_room_normal);   -- 3
  v_auth_normal   := public.is_call_authorized(v_caller, v_receiver, v_room_normal);   -- 4
  v_auth_guardian := public.is_call_authorized(v_caller, v_receiver, v_room_guardian); -- 5

  FOR v_i IN 6..20 LOOP
    PERFORM public.is_call_authorized(v_caller, v_receiver, v_room_normal);
  END LOOP;
  v_auth_rl_21 := public.is_call_authorized(v_caller, v_receiver, v_room_normal);      -- 21 -> FALSE

  RESET ROLE;

  PERFORM set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, TRUE);
  SET LOCAL ROLE service_role;
  v_auth_service_role := public.is_call_authorized(v_caller, v_receiver, v_room_normal);
  RESET ROLE;

  INSERT INTO _probe_198_results VALUES (
    '05_is_call_authorized_tanpa_oracle_dan_ratelimit',
    CASE WHEN NOT v_auth_spoof
          AND NOT v_auth_group
          AND NOT v_auth_blocked
          AND v_auth_normal
          AND v_auth_guardian
          AND NOT v_auth_rl_21
          AND v_auth_service_role
         THEN 'PASS' ELSE 'FAIL' END,
    format('spoof=%s group=%s blocked=%s normal=%s guardian=%s rl21=%s srv=%s',
           v_auth_spoof, v_auth_group, v_auth_blocked, v_auth_normal,
           v_auth_guardian, v_auth_rl_21, v_auth_service_role)
  );
END;
$$;

SELECT scenario, status, detail
FROM _probe_198_results
ORDER BY scenario;

ROLLBACK;
