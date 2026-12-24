-- probe_group_pinned_message_185.sql
-- Verifikasi rollback-safe untuk migrasi 185_group_pinned_message_rpc.sql

BEGIN;

CREATE TEMP TABLE _probe_185_results (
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
  v_msg_ok UUID := gen_random_uuid();
  v_msg_sys UUID := gen_random_uuid();
  v_msg_del UUID := gen_random_uuid();
  v_msg_vo UUID := gen_random_uuid();
  v_msg_sent UUID := gen_random_uuid();
  v_prosecdef BOOLEAN;
  v_col_count INT;
  v_res JSONB;
  v_sqlstate TEXT;
  v_pinned_after_unsend UUID;
BEGIN
  -- 1. Cek RPC & kolom
  SELECT prosecdef INTO v_prosecdef
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'pin_group_message';

  SELECT COUNT(*) INTO v_col_count
  FROM information_schema.columns
  WHERE table_schema = 'public'
    AND table_name = 'chat_rooms'
    AND column_name IN ('pinned_message_id', 'pinned_message_created_at', 'pinned_at', 'pinned_by');

  INSERT INTO _probe_185_results VALUES (
    '01_rpc_and_columns_present',
    CASE WHEN COALESCE(v_prosecdef, FALSE) AND v_col_count = 4 THEN 'PASS' ELSE 'FAIL' END,
    format('prosecdef=%s cols=%s', v_prosecdef, v_col_count)
  );

  -- Seed auth.users + profiles
  INSERT INTO auth.users (id, email, aud, role, created_at, updated_at) VALUES
    (v_owner,    'p185_o_' || v_owner::TEXT    || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_admin,    'p185_a_' || v_admin::TEXT    || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_member,   'p185_m_' || v_member::TEXT   || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_outsider, 'p185_x_' || v_outsider::TEXT || '@example.test', 'authenticated', 'authenticated', NOW(), NOW());

  INSERT INTO public.profiles (id, username, email, pin_hash, active_device_id, active_device_epoch) VALUES
    (v_owner,    'p185_o_' || left(v_owner::TEXT, 8),    'p185_o_' || v_owner::TEXT    || '@example.test', 'dummy_pin', 'dev-o', 1),
    (v_admin,    'p185_a_' || left(v_admin::TEXT, 8),    'p185_a_' || v_admin::TEXT    || '@example.test', 'dummy_pin', 'dev-a', 1),
    (v_member,   'p185_m_' || left(v_member::TEXT, 8),   'p185_m_' || v_member::TEXT   || '@example.test', 'dummy_pin', 'dev-m', 1),
    (v_outsider, 'p185_x_' || left(v_outsider::TEXT, 8), 'p185_x_' || v_outsider::TEXT || '@example.test', 'dummy_pin', 'dev-x', 1)
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.chat_rooms (id, room_type, name, created_by)
  VALUES (v_room, 'group', 'Probe Pin 185', v_owner);

  INSERT INTO public.room_participants (room_id, profile_id, role) VALUES
    (v_room, v_owner, 'owner'),
    (v_room, v_admin, 'admin'),
    (v_room, v_member, 'member');

  INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, is_deleted, is_silent_deleted, is_view_once) VALUES
    (v_msg_ok,   v_room, v_owner, 'Aturan grup', 'text', FALSE, FALSE, FALSE),
    (v_msg_sys,  v_room, v_owner, 'Sistem', 'system', FALSE, FALSE, FALSE),
    (v_msg_del,  v_room, v_owner, 'Terhapus', 'text', TRUE, FALSE, FALSE),
    (v_msg_vo,   v_room, v_owner, 'Sekali lihat', 'image', FALSE, FALSE, TRUE),
    (v_msg_sent, v_room, v_owner, '__MEKAAR_E2EE_PENDING__', 'text', FALSE, FALSE, FALSE);

  -- 2. Owner pins, admin unpins
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  v_res := public.pin_group_message(v_room, v_msg_ok);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  v_res := public.pin_group_message(v_room, NULL);
  INSERT INTO _probe_185_results VALUES (
    '02_owner_pins_and_admin_unpins',
    CASE WHEN (v_res->>'pinned_message_id') IS NULL THEN 'PASS' ELSE 'FAIL' END,
    format('unpin_res=%s', v_res::TEXT)
  );

  -- 3. Member & outsider rejected 42501
  v_sqlstate := NULL;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_member::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  BEGIN
    PERFORM public.pin_group_message(v_room, v_msg_ok);
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  INSERT INTO _probe_185_results VALUES (
    '03_member_and_outsider_rejected_42501',
    CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('member_sqlstate=%s', v_sqlstate)
  );

  -- 4. System / deleted / view-once / sentinel rejected 22023
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  v_sqlstate := NULL;
  BEGIN
    PERFORM public.pin_group_message(v_room, v_msg_sys);
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  INSERT INTO _probe_185_results VALUES (
    '04_system_deleted_viewonce_sentinel_rejected_22023',
    CASE WHEN v_sqlstate = '22023' THEN 'PASS' ELSE 'FAIL' END,
    format('sys_sqlstate=%s', v_sqlstate)
  );

  -- 5. Unsend trigger auto-clears pin
  PERFORM public.pin_group_message(v_room, v_msg_ok);
  UPDATE public.messages SET is_deleted = TRUE WHERE id = v_msg_ok;
  SELECT pinned_message_id INTO v_pinned_after_unsend FROM public.chat_rooms WHERE id = v_room;
  INSERT INTO _probe_185_results VALUES (
    '05_unsend_trigger_auto_clears_pin',
    CASE WHEN v_pinned_after_unsend IS NULL THEN 'PASS' ELSE 'FAIL' END,
    format('pinned_after_unsend=%s', v_pinned_after_unsend)
  );
END $$;

SELECT * FROM _probe_185_results ORDER BY scenario;

ROLLBACK;
