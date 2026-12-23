-- ==============================================================================
-- Probe SQL Live: Migrasi 183 (add_group_members initial history_cleared_at)
--
-- Prasyarat: Migrasi 179, 180, dan 183 sudah diterapkan di database target.
-- Aman dijalankan di Supabase SQL Editor atau `psql` sesudah migrasi 183
-- diterapkan. Seluruh mutasi uji dibungkus BEGIN ... ROLLBACK sehingga tidak
-- meninggalkan data uji di database.
-- ==============================================================================

BEGIN;

CREATE TEMP TABLE _probe_183_results (
  scenario TEXT NOT NULL,
  status TEXT NOT NULL,
  detail TEXT NOT NULL
) ON COMMIT DROP;

DO $$
DECLARE
  v_owner           UUID := gen_random_uuid();
  v_admin           UUID := gen_random_uuid();
  v_member_null     UUID := gen_random_uuid();
  v_member_cleared  UUID := gen_random_uuid();
  v_target_new      UUID := gen_random_uuid();
  v_target_former   UUID := gen_random_uuid();
  v_blocked         UUID := gen_random_uuid();
  v_outsider        UUID := gen_random_uuid();
  v_room_id         UUID := gen_random_uuid();
  v_rpc_secdef      BOOLEAN;
  v_before_ts       TIMESTAMPTZ := NOW();
  v_orig_cleared_at TIMESTAMPTZ := NOW() - INTERVAL '3 hours';
  v_added           UUID[];
  v_del_at          TIMESTAMPTZ;
  v_joined_at       TIMESTAMPTZ;
  v_hist_clr        TIMESTAMPTZ;
  v_owner_hist_clr  TIMESTAMPTZ;
  v_member_hist_clr TIMESTAMPTZ;
  v_role            TEXT;
  v_sp_enabled      BOOLEAN;
  v_err_member      TEXT;
  v_err_out         TEXT;
  v_blocked_exists  BOOLEAN;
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

  INSERT INTO _probe_183_results VALUES (
    '01_rpc_present_and_secured',
    CASE WHEN v_rpc_secdef THEN 'PASS' ELSE 'FAIL' END,
    'prosecdef=' || v_rpc_secdef::TEXT
  );

  -- Seed auth.users & public.profiles sintetis (FK profiles_id_fkey + NOT NULL)
  INSERT INTO auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at
  ) VALUES
    (v_owner,          'authenticated', 'authenticated', 'g183_o_'  || v_owner::TEXT          || '@example.test', '', NOW(), NOW(), NOW()),
    (v_admin,          'authenticated', 'authenticated', 'g183_a_'  || v_admin::TEXT          || '@example.test', '', NOW(), NOW(), NOW()),
    (v_member_null,    'authenticated', 'authenticated', 'g183_mn_' || v_member_null::TEXT    || '@example.test', '', NOW(), NOW(), NOW()),
    (v_member_cleared, 'authenticated', 'authenticated', 'g183_mc_' || v_member_cleared::TEXT || '@example.test', '', NOW(), NOW(), NOW()),
    (v_target_new,     'authenticated', 'authenticated', 'g183_n_'  || v_target_new::TEXT     || '@example.test', '', NOW(), NOW(), NOW()),
    (v_target_former,  'authenticated', 'authenticated', 'g183_f_'  || v_target_former::TEXT  || '@example.test', '', NOW(), NOW(), NOW()),
    (v_blocked,        'authenticated', 'authenticated', 'g183_b_'  || v_blocked::TEXT        || '@example.test', '', NOW(), NOW(), NOW()),
    (v_outsider,       'authenticated', 'authenticated', 'g183_x_'  || v_outsider::TEXT       || '@example.test', '', NOW(), NOW(), NOW())
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.profiles (id, username, email, pin_hash) VALUES
    (v_owner,          'g183_o_'  || left(v_owner::TEXT, 8),          'g183_o_'  || v_owner::TEXT          || '@example.test', repeat('0', 64)),
    (v_admin,          'g183_a_'  || left(v_admin::TEXT, 8),          'g183_a_'  || v_admin::TEXT          || '@example.test', repeat('0', 64)),
    (v_member_null,    'g183_mn_' || left(v_member_null::TEXT, 8),    'g183_mn_' || v_member_null::TEXT    || '@example.test', repeat('0', 64)),
    (v_member_cleared, 'g183_mc_' || left(v_member_cleared::TEXT, 8), 'g183_mc_' || v_member_cleared::TEXT || '@example.test', repeat('0', 64)),
    (v_target_new,     'g183_n_'  || left(v_target_new::TEXT, 8),     'g183_n_'  || v_target_new::TEXT     || '@example.test', repeat('0', 64)),
    (v_target_former,  'g183_f_'  || left(v_target_former::TEXT, 8),  'g183_f_'  || v_target_former::TEXT  || '@example.test', repeat('0', 64)),
    (v_blocked,        'g183_b_'  || left(v_blocked::TEXT, 8),        'g183_b_'  || v_blocked::TEXT        || '@example.test', repeat('0', 64)),
    (v_outsider,       'g183_x_'  || left(v_outsider::TEXT, 8),       'g183_x_'  || v_outsider::TEXT       || '@example.test', repeat('0', 64))
  ON CONFLICT (id) DO NOTHING;

  -- Seed grup dengan members_can_invite=FALSE dan screenshot_protection_enabled=FALSE
  INSERT INTO public.chat_rooms (id, room_type, members_can_invite, screenshot_protection_enabled)
  VALUES (v_room_id, 'group', FALSE, FALSE);

  INSERT INTO public.room_participants (
    room_id, profile_id, role, deleted_at, history_cleared_at, screenshot_protection_enabled
  ) VALUES
    (v_room_id, v_owner,          'owner',  NULL,                     NULL,                      FALSE),
    (v_room_id, v_admin,          'admin',  NULL,                     NULL,                      FALSE),
    (v_room_id, v_member_null,    'member', NULL,                     NULL,                      FALSE),
    (v_room_id, v_member_cleared, 'member', NULL,                     v_orig_cleared_at,         FALSE),
    (v_room_id, v_target_former,  'admin',  NOW() - INTERVAL '1 day', NOW() - INTERVAL '2 days', TRUE);

  INSERT INTO public.user_blocks (blocker_id, blocked_id)
  VALUES (v_admin, v_blocked);

  -- 02: Anggota baru hasil RPC punya history_cleared_at & joined_at tidak NULL >= waktu penambahan
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  v_added := public.add_group_members(v_room_id, ARRAY[v_target_new]);

  SELECT deleted_at, joined_at, history_cleared_at, role, screenshot_protection_enabled
  INTO v_del_at, v_joined_at, v_hist_clr, v_role, v_sp_enabled
  FROM public.room_participants
  WHERE room_id = v_room_id AND profile_id = v_target_new;

  INSERT INTO _probe_183_results VALUES (
    '02_new_member_history_cleared_at_set',
    CASE
      WHEN v_added = ARRAY[v_target_new]
       AND v_del_at IS NULL
       AND v_role = 'member'
       AND v_hist_clr IS NOT NULL
       AND v_hist_clr >= v_before_ts
       AND v_joined_at IS NOT NULL
       AND v_joined_at >= v_before_ts
       AND v_sp_enabled = FALSE
      THEN 'PASS' ELSE 'FAIL'
    END,
    format(
      'added_len=%s role=%s hist_clr_ok=%s joined_ok=%s sp=%s',
      COALESCE(array_length(v_added, 1), 0),
      COALESCE(v_role, 'null'),
      (v_hist_clr IS NOT NULL AND v_hist_clr >= v_before_ts),
      (v_joined_at IS NOT NULL AND v_joined_at >= v_before_ts),
      COALESCE(v_sp_enabled::TEXT, 'null')
    )
  );

  -- 03: Mantan anggota bergabung kembali (guard migrasi 180 tidak regresi, history_cleared_at >= v_before_ts)
  v_added := public.add_group_members(v_room_id, ARRAY[v_target_former]);

  SELECT deleted_at, joined_at, history_cleared_at, role, screenshot_protection_enabled
  INTO v_del_at, v_joined_at, v_hist_clr, v_role, v_sp_enabled
  FROM public.room_participants
  WHERE room_id = v_room_id AND profile_id = v_target_former;

  INSERT INTO _probe_183_results VALUES (
    '03_former_member_rejoin_clears_history',
    CASE
      WHEN v_added = ARRAY[v_target_former]
       AND v_del_at IS NULL
       AND v_role = 'member'
       AND v_hist_clr IS NOT NULL
       AND v_hist_clr >= v_before_ts
       AND v_joined_at IS NOT NULL
       AND v_joined_at >= v_before_ts
       AND v_sp_enabled = FALSE
      THEN 'PASS' ELSE 'FAIL'
    END,
    format(
      'added_len=%s role=%s hist_clr_ok=%s joined_ok=%s sp=%s',
      COALESCE(array_length(v_added, 1), 0),
      COALESCE(v_role, 'null'),
      (v_hist_clr IS NOT NULL AND v_hist_clr >= v_before_ts),
      (v_joined_at IS NOT NULL AND v_joined_at >= v_before_ts),
      COALESCE(v_sp_enabled::TEXT, 'null')
    )
  );

  -- 04: Anggota aktif dengan history_cleared_at terdahulu tidak berubah saat ditambah ulang
  v_added := public.add_group_members(v_room_id, ARRAY[v_member_cleared]);

  SELECT history_cleared_at
  INTO v_hist_clr
  FROM public.room_participants
  WHERE room_id = v_room_id AND profile_id = v_member_cleared;

  INSERT INTO _probe_183_results VALUES (
    '04_active_member_readd_preserves_history_cleared_at',
    CASE
      WHEN COALESCE(array_length(v_added, 1), 0) = 0
       AND v_hist_clr IS NOT DISTINCT FROM v_orig_cleared_at
      THEN 'PASS' ELSE 'FAIL'
    END,
    format(
      'added_len=%s unchanged=%s',
      COALESCE(array_length(v_added, 1), 0),
      (v_hist_clr IS NOT DISTINCT FROM v_orig_cleared_at)
    )
  );

  -- 05: Pendiri grup (owner) dan anggota aktif lama dengan history_cleared_at NULL tetap NULL
  v_added := public.add_group_members(v_room_id, ARRAY[v_owner, v_member_null]);

  SELECT history_cleared_at INTO v_owner_hist_clr
  FROM public.room_participants
  WHERE room_id = v_room_id AND profile_id = v_owner;

  SELECT history_cleared_at INTO v_member_hist_clr
  FROM public.room_participants
  WHERE room_id = v_room_id AND profile_id = v_member_null;

  INSERT INTO _probe_183_results VALUES (
    '05_active_founder_null_history_preserved',
    CASE
      WHEN COALESCE(array_length(v_added, 1), 0) = 0
       AND v_owner_hist_clr IS NULL
       AND v_member_hist_clr IS NULL
      THEN 'PASS' ELSE 'FAIL'
    END,
    format(
      'added_len=%s owner_null=%s member_null=%s',
      COALESCE(array_length(v_added, 1), 0),
      (v_owner_hist_clr IS NULL),
      (v_member_hist_clr IS NULL)
    )
  );

  -- 06: Target terblokir tersaring, member saat members_can_invite=FALSE ditolak 42501, outsider P0002
  v_added := public.add_group_members(v_room_id, ARRAY[v_blocked]);

  SELECT EXISTS (
    SELECT 1
    FROM public.room_participants
    WHERE room_id = v_room_id
      AND profile_id = v_blocked
  ) INTO v_blocked_exists;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_member_null::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  BEGIN
    PERFORM public.add_group_members(v_room_id, ARRAY[v_blocked]);
    v_err_member := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    v_err_member := SQLSTATE;
  END;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_outsider::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  BEGIN
    PERFORM public.add_group_members(v_room_id, ARRAY[v_blocked]);
    v_err_out := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    v_err_out := SQLSTATE;
  END;

  INSERT INTO _probe_183_results VALUES (
    '06_blocked_and_auth_guards_intact',
    CASE
      WHEN COALESCE(array_length(v_added, 1), 0) = 0
       AND NOT v_blocked_exists
       AND v_err_member = '42501'
       AND v_err_out = 'P0002'
      THEN 'PASS' ELSE 'FAIL'
    END,
    format(
      'blocked_added_len=%s blocked_row_absent=%s member_sqlstate=%s outsider_sqlstate=%s',
      COALESCE(array_length(v_added, 1), 0),
      (NOT v_blocked_exists),
      v_err_member,
      v_err_out
    )
  );
END;
$$;

SELECT scenario, status, detail FROM _probe_183_results ORDER BY scenario;

ROLLBACK;
