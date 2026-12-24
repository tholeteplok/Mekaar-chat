-- probe_group_about_186.sql
-- Verifikasi rollback-safe untuk migrasi 186_harden_group_about_owner_admin_only.sql

BEGIN;

CREATE TEMP TABLE _probe_186_results (
  scenario TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  detail TEXT
) ON COMMIT DROP;

DO $$
DECLARE
  v_owner UUID := gen_random_uuid();
  v_admin UUID := gen_random_uuid();
  v_member UUID := gen_random_uuid();
  v_outsider UUID := gen_random_uuid();
  v_room UUID := gen_random_uuid();
  v_desc TEXT;
  v_sqlstate TEXT;
BEGIN
  INSERT INTO auth.users (id, email, aud, role, created_at, updated_at) VALUES
    (v_owner,    'p186_o_' || v_owner::TEXT    || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_admin,    'p186_a_' || v_admin::TEXT    || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_member,   'p186_m_' || v_member::TEXT   || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_outsider, 'p186_x_' || v_outsider::TEXT || '@example.test', 'authenticated', 'authenticated', NOW(), NOW());

  INSERT INTO public.profiles (id, username, email, pin_hash, active_device_id, active_device_epoch) VALUES
    (v_owner,    'p186_o_' || left(v_owner::TEXT, 8),    'p186_o_' || v_owner::TEXT    || '@example.test', 'dummy_pin', 'dev-o', 1),
    (v_admin,    'p186_a_' || left(v_admin::TEXT, 8),    'p186_a_' || v_admin::TEXT    || '@example.test', 'dummy_pin', 'dev-a', 1),
    (v_member,   'p186_m_' || left(v_member::TEXT, 8),   'p186_m_' || v_member::TEXT   || '@example.test', 'dummy_pin', 'dev-m', 1),
    (v_outsider, 'p186_x_' || left(v_outsider::TEXT, 8), 'p186_x_' || v_outsider::TEXT || '@example.test', 'dummy_pin', 'dev-x', 1)
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.chat_rooms (id, room_type, name, created_by, members_can_edit_info)
  VALUES (v_room, 'group', 'Probe About 186', v_owner, TRUE);

  INSERT INTO public.room_participants (room_id, profile_id, role) VALUES
    (v_room, v_owner, 'owner'),
    (v_room, v_admin, 'admin'),
    (v_room, v_member, 'member');

  -- 1. Owner sets, admin updates & clears with ''
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  PERFORM public.update_group_info(v_room, NULL, 'Aturan awal grup', NULL);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  PERFORM public.update_group_info(v_room, NULL, 'Aturan terbaru', NULL);
  SELECT description INTO v_desc FROM public.chat_rooms WHERE id = v_room;
  PERFORM public.update_group_info(v_room, NULL, '   ', NULL);
  INSERT INTO _probe_186_results VALUES (
    '01_owner_and_admin_update_and_clear_about',
    CASE
      WHEN v_desc = 'Aturan terbaru'
       AND (SELECT description FROM public.chat_rooms WHERE id = v_room) IS NULL
      THEN 'PASS' ELSE 'FAIL'
    END,
    format('updated=%s cleared_null=%s', v_desc, (SELECT description IS NULL FROM public.chat_rooms WHERE id = v_room))
  );

  -- 2. Member rejected even when members_can_edit_info = TRUE
  v_sqlstate := NULL;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_member::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  BEGIN
    PERFORM public.update_group_info(v_room, NULL, 'Diubah member', NULL);
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  INSERT INTO _probe_186_results VALUES (
    '02_member_rejected_even_when_members_can_edit_info_true',
    CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s', v_sqlstate)
  );

  -- 3. Outsider rejected 42501
  v_sqlstate := NULL;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_outsider::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  BEGIN
    PERFORM public.update_group_info(v_room, NULL, 'Diubah outsider', NULL);
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  INSERT INTO _probe_186_results VALUES (
    '03_outsider_rejected_42501',
    CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s', v_sqlstate)
  );

  -- 4. Over 2000 chars rejected 22023
  v_sqlstate := NULL;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  BEGIN
    PERFORM public.update_group_info(v_room, NULL, repeat('a', 2001), NULL);
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  INSERT INTO _probe_186_results VALUES (
    '04_over_2000_chars_rejected_22023',
    CASE WHEN v_sqlstate = '22023' THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s', v_sqlstate)
  );
END $$;

SELECT * FROM _probe_186_results ORDER BY scenario;

ROLLBACK;
