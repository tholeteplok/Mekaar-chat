-- ==============================================================================
-- Probe SQL Live: Migrasi 179 (add_group_members RPC)
--
-- Aman dijalankan di Supabase SQL Editor atau `psql` sesudah migrasi 179
-- diterapkan. Seluruh mutasi uji dibungkus BEGIN ... ROLLBACK.
-- ==============================================================================

BEGIN;

CREATE TEMP TABLE _probe_results (
  scenario TEXT NOT NULL,
  status TEXT NOT NULL,
  detail TEXT NOT NULL
) ON COMMIT DROP;

DO $$
DECLARE
  v_owner         UUID := gen_random_uuid();
  v_admin         UUID := gen_random_uuid();
  v_member        UUID := gen_random_uuid();
  v_target_new    UUID := gen_random_uuid();
  v_target_new2   UUID := gen_random_uuid();
  v_target_former UUID := gen_random_uuid();
  v_blocked       UUID := gen_random_uuid();
  v_outsider      UUID := gen_random_uuid();
  v_room_id       UUID := gen_random_uuid();
  v_rpc_secdef    BOOLEAN;
  v_added         UUID[];
  v_added2        UUID[];
  v_sp_enabled    BOOLEAN;
  v_del_at        TIMESTAMPTZ;
  v_hist_clr      TIMESTAMPTZ;
  v_role          TEXT;
  v_err_off       TEXT;
  v_err_out       TEXT;
BEGIN
  -- 01: Cek RPC ada & SECURITY DEFINER
  SELECT EXISTS (
    SELECT 1
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'add_group_members'
      AND p.prosecdef = TRUE
  ) INTO v_rpc_secdef;

  INSERT INTO _probe_results VALUES (
    '01_rpc_present_and_secured',
    CASE WHEN v_rpc_secdef THEN 'PASS' ELSE 'FAIL' END,
    'prosecdef=' || v_rpc_secdef::TEXT
  );

  -- Seed user uji
  INSERT INTO auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at
  ) VALUES
    (v_owner,         'authenticated', 'authenticated', 'g179_o_'  || v_owner::TEXT         || '@example.test', '', NOW(), NOW(), NOW()),
    (v_admin,         'authenticated', 'authenticated', 'g179_a_'  || v_admin::TEXT         || '@example.test', '', NOW(), NOW(), NOW()),
    (v_member,        'authenticated', 'authenticated', 'g179_m_'  || v_member::TEXT        || '@example.test', '', NOW(), NOW(), NOW()),
    (v_target_new,    'authenticated', 'authenticated', 'g179_n1_' || v_target_new::TEXT    || '@example.test', '', NOW(), NOW(), NOW()),
    (v_target_new2,   'authenticated', 'authenticated', 'g179_n2_' || v_target_new2::TEXT   || '@example.test', '', NOW(), NOW(), NOW()),
    (v_target_former, 'authenticated', 'authenticated', 'g179_f_'  || v_target_former::TEXT || '@example.test', '', NOW(), NOW(), NOW()),
    (v_blocked,       'authenticated', 'authenticated', 'g179_b_'  || v_blocked::TEXT       || '@example.test', '', NOW(), NOW(), NOW()),
    (v_outsider,      'authenticated', 'authenticated', 'g179_x_'  || v_outsider::TEXT      || '@example.test', '', NOW(), NOW(), NOW())
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.profiles (id, username, email, pin_hash) VALUES
    (v_owner,         'g179_o_'  || left(v_owner::TEXT, 8),         'g179_o_'  || v_owner::TEXT         || '@example.test', repeat('0', 64)),
    (v_admin,         'g179_a_'  || left(v_admin::TEXT, 8),         'g179_a_'  || v_admin::TEXT         || '@example.test', repeat('0', 64)),
    (v_member,        'g179_m_'  || left(v_member::TEXT, 8),        'g179_m_'  || v_member::TEXT        || '@example.test', repeat('0', 64)),
    (v_target_new,    'g179_n1_' || left(v_target_new::TEXT, 8),    'g179_n1_' || v_target_new::TEXT    || '@example.test', repeat('0', 64)),
    (v_target_new2,   'g179_n2_' || left(v_target_new2::TEXT, 8),   'g179_n2_' || v_target_new2::TEXT   || '@example.test', repeat('0', 64)),
    (v_target_former, 'g179_f_'  || left(v_target_former::TEXT, 8), 'g179_f_'  || v_target_former::TEXT || '@example.test', repeat('0', 64)),
    (v_blocked,       'g179_b_'  || left(v_blocked::TEXT, 8),       'g179_b_'  || v_blocked::TEXT       || '@example.test', repeat('0', 64)),
    (v_outsider,      'g179_x_'  || left(v_outsider::TEXT, 8),      'g179_x_'  || v_outsider::TEXT      || '@example.test', repeat('0', 64))
  ON CONFLICT (id) DO NOTHING;

  -- Seed grup dengan members_can_invite=FALSE dan screenshot_protection_enabled=FALSE
  INSERT INTO public.chat_rooms (id, room_type, members_can_invite, screenshot_protection_enabled)
  VALUES (v_room_id, 'group', FALSE, FALSE);

  INSERT INTO public.room_participants (room_id, profile_id, role, deleted_at, screenshot_protection_enabled)
  VALUES
    (v_room_id, v_owner,         'owner',  NULL, FALSE),
    (v_room_id, v_admin,         'admin',  NULL, FALSE),
    (v_room_id, v_member,        'member', NULL, FALSE),
    (v_room_id, v_target_former, 'admin',  NOW() - INTERVAL '1 day', TRUE);

  INSERT INTO public.user_blocks (blocker_id, blocked_id)
  VALUES (v_admin, v_blocked);

  -- 02: Admin menambah anggota baru + target terblokir tersaring + ikut kebijakan screenshot room
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin, 'role', 'authenticated')::TEXT, true);
  v_added := public.add_group_members(v_room_id, ARRAY[v_target_new, v_blocked]);

  SELECT screenshot_protection_enabled INTO v_sp_enabled
  FROM public.room_participants
  WHERE room_id = v_room_id AND profile_id = v_target_new AND deleted_at IS NULL;

  INSERT INTO _probe_results VALUES (
    '02_admin_adds_new_member_and_filters_blocked',
    CASE WHEN v_added = ARRAY[v_target_new] AND v_sp_enabled = FALSE THEN 'PASS' ELSE 'FAIL' END,
    'added_len=' || COALESCE(array_length(v_added, 1), 0)::TEXT || ' sp=' || COALESCE(v_sp_enabled::TEXT, 'null')
  );

  -- 03: Ketuk ganda idempoten
  v_added2 := public.add_group_members(v_room_id, ARRAY[v_target_new]);
  INSERT INTO _probe_results VALUES (
    '03_idempotent_double_tap',
    CASE WHEN COALESCE(array_length(v_added2, 1), 0) = 0 THEN 'PASS' ELSE 'FAIL' END,
    'added_len=' || COALESCE(array_length(v_added2, 1), 0)::TEXT
  );

  -- 04: Mantan anggota bergabung kembali (role direset member, deleted_at NULL, history_cleared_at terisi, sp ikut room)
  v_added := public.add_group_members(v_room_id, ARRAY[v_target_former]);
  SELECT deleted_at, history_cleared_at, role, screenshot_protection_enabled
  INTO v_del_at, v_hist_clr, v_role, v_sp_enabled
  FROM public.room_participants
  WHERE room_id = v_room_id AND profile_id = v_target_former;

  INSERT INTO _probe_results VALUES (
    '04_former_member_rejoins_with_cleared_history',
    CASE
      WHEN v_added = ARRAY[v_target_former]
       AND v_del_at IS NULL
       AND v_hist_clr IS NOT NULL
       AND v_role = 'member'
       AND v_sp_enabled = FALSE
      THEN 'PASS' ELSE 'FAIL'
    END,
    'role=' || COALESCE(v_role, 'null') || ' hist_clr=' || (v_hist_clr IS NOT NULL)::TEXT || ' sp=' || COALESCE(v_sp_enabled::TEXT, 'null')
  );

  -- 05: Member biasa ditolak saat members_can_invite=FALSE, diizinkan saat TRUE
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_member, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.add_group_members(v_room_id, ARRAY[v_target_new2]);
    v_err_off := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    v_err_off := SQLSTATE;
  END;

  UPDATE public.chat_rooms SET members_can_invite = TRUE WHERE id = v_room_id;
  v_added := public.add_group_members(v_room_id, ARRAY[v_target_new2]);

  INSERT INTO _probe_results VALUES (
    '05_member_rejected_when_invite_off_allowed_when_on',
    CASE WHEN v_err_off = '42501' AND v_added = ARRAY[v_target_new2] THEN 'PASS' ELSE 'FAIL' END,
    'off_sqlstate=' || v_err_off || ' on_added_len=' || COALESCE(array_length(v_added, 1), 0)::TEXT
  );

  -- 06: Orang luar ditolak P0002
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_outsider, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.add_group_members(v_room_id, ARRAY[v_blocked]);
    v_err_out := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    v_err_out := SQLSTATE;
  END;

  INSERT INTO _probe_results VALUES (
    '06_outsider_rejected',
    CASE WHEN v_err_out = 'P0002' THEN 'PASS' ELSE 'FAIL' END,
    'sqlstate=' || v_err_out
  );
END;
$$;

SELECT scenario, status, detail FROM _probe_results ORDER BY scenario;

ROLLBACK;
