-- probe_revoke_direct_insert_192.sql
-- Verifikasi rollback-safe untuk migrasi 192_revoke_direct_insert_chat_rooms_and_participants.sql

BEGIN;

CREATE TEMP TABLE _probe_192_results (
  scenario TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  detail TEXT
) ON COMMIT DROP;

DO $$
DECLARE
  v_user_a UUID := gen_random_uuid();
  v_user_b UUID := gen_random_uuid();
  v_user_c UUID := gen_random_uuid();
  v_empty_room UUID := gen_random_uuid();
  v_foreign_room UUID := gen_random_uuid();
  v_dm_room UUID;
  v_group_room UUID;
  v_added UUID[];
  v_sqlstate TEXT;
BEGIN
  -- Seed auth.users + profiles (ON CONFLICT aman terhadap trigger on_auth_user_created)
  INSERT INTO auth.users (id, email, aud, role, created_at, updated_at) VALUES
    (v_user_a, 'p192_a_' || v_user_a::TEXT || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_user_b, 'p192_b_' || v_user_b::TEXT || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_user_c, 'p192_c_' || v_user_c::TEXT || '@example.test', 'authenticated', 'authenticated', NOW(), NOW());

  INSERT INTO public.profiles (id, username, email, pin_hash, active_device_id, active_device_epoch) VALUES
    (v_user_a, 'p192_a_' || left(v_user_a::TEXT, 8), 'p192_a_' || v_user_a::TEXT || '@example.test', 'dummy', 'dev-a', 1),
    (v_user_b, 'p192_b_' || left(v_user_b::TEXT, 8), 'p192_b_' || v_user_b::TEXT || '@example.test', 'dummy', 'dev-b', 1),
    (v_user_c, 'p192_c_' || left(v_user_c::TEXT, 8), 'p192_c_' || v_user_c::TEXT || '@example.test', 'dummy', 'dev-c', 1)
  ON CONFLICT (id) DO NOTHING;

  UPDATE public.profiles
  SET chat_invitation_mode = 'everyone',
      group_invitation_mode = 'everyone'
  WHERE id = v_user_b;

  UPDATE public.profiles
  SET chat_invitation_mode = 'approved_only',
      group_invitation_mode = 'approved_only'
  WHERE id = v_user_c;

  -- Seed room kosong & room milik orang lain (sebagai pemilik tabel)
  INSERT INTO public.chat_rooms (id, room_type, name, created_by) VALUES
    (v_empty_room, 'normal', NULL, v_user_b),
    (v_foreign_room, 'normal', NULL, v_user_b);
  INSERT INTO public.room_participants (room_id, profile_id, role) VALUES
    (v_foreign_room, v_user_b, 'owner');

  -- Beralih ke role authenticated agar grant & RLS diuji nyata
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_user_a::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  SET LOCAL ROLE authenticated;

  -- 1. Insert langsung chat_rooms ditolak
  v_sqlstate := NULL;
  BEGIN
    INSERT INTO public.chat_rooms (room_type) VALUES ('normal');
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  RESET ROLE;
  INSERT INTO _probe_192_results VALUES (
    '01_direct_insert_chat_rooms_rejected',
    CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s', v_sqlstate)
  );

  -- 2. Insert langsung room_participants ke room baru kosong ditolak
  SET LOCAL ROLE authenticated;
  v_sqlstate := NULL;
  BEGIN
    INSERT INTO public.room_participants (room_id, profile_id) VALUES (v_empty_room, v_user_a);
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  RESET ROLE;
  INSERT INTO _probe_192_results VALUES (
    '02_direct_insert_room_participants_empty_room_rejected',
    CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s', v_sqlstate)
  );

  -- 3. Insert langsung peserta ke room orang lain ditolak
  SET LOCAL ROLE authenticated;
  v_sqlstate := NULL;
  BEGIN
    INSERT INTO public.room_participants (room_id, profile_id) VALUES (v_foreign_room, v_user_a);
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  RESET ROLE;
  INSERT INTO _probe_192_results VALUES (
    '03_direct_insert_room_participants_foreign_room_rejected',
    CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s', v_sqlstate)
  );

  -- 4. RPC ruang langsung dengan dasar sah (target everyone) berhasil
  SET LOCAL ROLE authenticated;
  v_dm_room := public.get_or_create_direct_room(v_user_b, 'normal', TRUE);
  RESET ROLE;
  INSERT INTO _probe_192_results VALUES (
    '04_rpc_direct_room_valid_basis_succeeds',
    CASE WHEN v_dm_room IS NOT NULL THEN 'PASS' ELSE 'FAIL' END,
    format('room_id=%s', v_dm_room)
  );

  -- 5. RPC ruang langsung tanpa dasar (target approved_only) tetap 42501
  SET LOCAL ROLE authenticated;
  v_sqlstate := NULL;
  BEGIN
    PERFORM public.get_or_create_direct_room(v_user_c, 'normal', TRUE);
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  RESET ROLE;
  INSERT INTO _probe_192_results VALUES (
    '05_rpc_direct_room_no_basis_rejected_42501',
    CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s', v_sqlstate)
  );

  -- 6. Buat grup + tambah anggota lewat RPC SECURITY DEFINER tetap berhasil
  SET LOCAL ROLE authenticated;
  v_group_room := public.create_group_room('Probe Grup 192', NULL, NULL, ARRAY[]::UUID[]);
  v_added := public.add_group_members(v_group_room, ARRAY[v_user_b]);
  RESET ROLE;
  INSERT INTO _probe_192_results VALUES (
    '06_rpc_create_group_and_add_members_succeed',
    CASE WHEN v_group_room IS NOT NULL AND array_length(v_added, 1) = 1 THEN 'PASS' ELSE 'FAIL' END,
    format('group=%s added=%s', v_group_room, COALESCE(array_length(v_added, 1), 0))
  );
END $$;

SELECT * FROM _probe_192_results ORDER BY scenario;

ROLLBACK;
