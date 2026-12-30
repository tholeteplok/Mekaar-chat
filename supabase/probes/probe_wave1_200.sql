-- ==============================================================================
-- probe_wave1_200.sql
-- Verifikasi rollback-safe untuk migrasi
--   200_drop_legacy_get_user_inbox_uuid_overload.sql
--
-- Prasyarat:
--   - Migrasi 01..200 sudah diterapkan di proyek Supabase target via Supabase CLI
--     (JANGAN jalankan sebelum migrasi 200 live).
--   - Dijalankan sebagai role pemilik/postgres pada sesi bersih (tanpa transaksi
--     terbuka lain).
--
-- Hasil yang diharapkan:
--   - Seluruh baris skenario berstatus 'PASS' (termasuk audit kelas celah
--     SECURITY DEFINER + anon TANPA pengecualian fungsi trigger).
--   - Setiap fungsi SECURITY DEFINER di schema public yang dapat dieksekusi anon
--     di luar 3 allowlist berbasis grant migrasi repo muncul sebagai baris 'FAIL'
--     bernama untuk keputusan pemilik repo.
--   - Seluruh mutasi di-rollback otomatis (ROLLBACK di akhir berkas).
-- ==============================================================================

BEGIN;

CREATE TEMP TABLE _probe_200_results (
  scenario TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  detail TEXT
) ON COMMIT DROP;

DO $$
DECLARE
  v_owner UUID := gen_random_uuid();
  v_peer UUID := gen_random_uuid();
  v_other UUID := gen_random_uuid();

  v_room_owner UUID := gen_random_uuid();
  v_room_other UUID := gen_random_uuid();

  v_msg_owner UUID := gen_random_uuid();
  v_msg_other UUID := gen_random_uuid();

  v_inbox_cnt INT := 0;
  v_inbox_zero_cnt INT := 0;
  v_inbox_sigs TEXT := '';
  v_inbox_oid OID;
  v_uuid_oid OID;

  v_anon_exec BOOLEAN := TRUE;
  v_public_exec BOOLEAN := TRUE;
  v_auth_exec BOOLEAN := FALSE;
  v_srv_exec BOOLEAN := FALSE;

  v_sqlstate TEXT;
  v_res JSONB;

  v_uuid_anon_code TEXT := '';
  v_uuid_owner_code TEXT := '';
  v_uuid_other_code TEXT := '';
  v_uuid_srv_code TEXT := '';

  v_zero_anon_code TEXT := '';
  v_zero_owner_ok BOOLEAN := FALSE;
  v_zero_owner_detail TEXT := '';
  v_zero_other_ok BOOLEAN := FALSE;
  v_zero_other_detail TEXT := '';
  v_zero_srv_code TEXT := '';

  v_idem_clean_cnt INT := -1;
  v_idem_with_orphan_cnt INT := -1;
  v_idem_after_first_drop_cnt INT := -1;
  v_idem_after_second_drop_cnt INT := -1;
  v_idem_uuid_gone BOOLEAN := FALSE;
  v_idem_call_ok BOOLEAN := FALSE;

  v_trig_sigs TEXT[] := ARRAY[
    'public.guard_announcement_mode_messages()',
    'public.guard_permanent_username()',
    'public.guard_trip_permissions_update()',
    'public.guard_tombstoned_username()',
    'public.clear_pinned_message_on_delete()',
    'public.guard_username_format()'
  ];
  v_sig TEXT;
  v_oid OID;
  v_trig_checked INT := 0;
  v_trig_bad_cnt INT := 0;
  v_trig_bad_list TEXT := '';
  v_gst_oid OID;
  v_gst_pub_exec BOOLEAN := TRUE;
  v_gst_anon_exec BOOLEAN := FALSE;
  v_gst_auth_exec BOOLEAN := FALSE;

  v_allowlist_sigs TEXT[] := ARRAY[
    'public.get_app_update_policy()',
    'public.get_server_time()',
    'public.is_username_available(text)'
  ];
  v_allowlist_reasons TEXT[] := ARRAY[
    'migrasi 130 GRANT anon/authenticated: baca kebijakan versi minimum wajib U-04 pra-login',
    'migrasi 94 & 200 GRANT anon/authenticated (PUBLIC dicabut): sinkronisasi jam UTC lockout PIN pra-autentikasi',
    'migrasi 103/144/197 GRANT anon/authenticated/service_role: cek ketersediaan username saat registrasi'
  ];
  v_rec RECORD;
  v_allow_idx INT;
  v_allow_cnt INT := 0;
  v_unexpected_cnt INT := 0;
  v_unexpected_callable_cnt INT := 0;
  v_unexpected_trigger_cnt INT := 0;
  v_unexpected_list TEXT := '';
  v_rec_pub_exec BOOLEAN := FALSE;
  v_rec_is_trig BOOLEAN := FALSE;
  v_scenario_key TEXT;
BEGIN
  -- ── Fixture akun, room, dan pesan (sebagai postgres) ────────────────────────
  INSERT INTO auth.users (id, email, aud, role, created_at, updated_at) VALUES
    (v_owner, 'p200_o_' || v_owner::text || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_peer,  'p200_p_' || v_peer::text  || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_other, 'p200_x_' || v_other::text || '@example.test', 'authenticated', 'authenticated', NOW(), NOW());

  INSERT INTO public.profiles (id, username, email, pin_hash, is_suspended) VALUES
    (v_owner, 'p200o' || left(v_owner::text, 8), 'p200_o_' || v_owner::text || '@example.test', 'pin', FALSE),
    (v_peer,  'p200p' || left(v_peer::text, 8),  'p200_p_' || v_peer::text  || '@example.test', 'pin', FALSE),
    (v_other, 'p200x' || left(v_other::text, 8), 'p200_x_' || v_other::text || '@example.test', 'pin', FALSE)
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.chat_rooms (id, room_type, name, created_by, encryption_version, group_epoch) VALUES
    (v_room_owner, 'normal', 'P200 Owner Room', v_owner, 0, 1),
    (v_room_other, 'normal', 'P200 Other Room', v_other, 0, 1);

  INSERT INTO public.room_participants (room_id, profile_id, role, deleted_at, history_cleared_at) VALUES
    (v_room_owner, v_owner, 'member', NULL, NULL),
    (v_room_owner, v_peer,  'member', NULL, NULL),
    (v_room_other, v_other, 'member', NULL, NULL),
    (v_room_other, v_peer,  'member', NULL, NULL);

  INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, is_encrypted, is_control_event, encryption_version, created_at) VALUES
    (v_msg_owner, v_room_owner, v_peer, 'pesan owner', 'text', FALSE, FALSE, 0, NOW() - INTERVAL '10 seconds'),
    (v_msg_other, v_room_other, v_peer, 'pesan other', 'text', FALSE, FALSE, 0, NOW() - INTERVAL '5 seconds');

  -- ── 01. Tepat satu fungsi public.get_user_inbox() nol-argumen ───────────────
  SELECT
    COUNT(*)::INT,
    COUNT(*) FILTER (
      WHERE p.pronargs = 0
        AND pg_get_function_identity_arguments(p.oid) = ''
    )::INT,
    COALESCE(string_agg(p.oid::regprocedure::text, ', ' ORDER BY p.oid), '')
  INTO v_inbox_cnt, v_inbox_zero_cnt, v_inbox_sigs
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname = 'get_user_inbox';

  v_inbox_oid := to_regprocedure('public.get_user_inbox()');
  v_uuid_oid := to_regprocedure('public.get_user_inbox(uuid)');

  INSERT INTO _probe_200_results VALUES (
    '01_get_user_inbox_single_zero_arg_overload',
    CASE WHEN v_inbox_cnt = 1
          AND v_inbox_zero_cnt = 1
          AND v_inbox_oid IS NOT NULL
          AND v_uuid_oid IS NULL
         THEN 'PASS' ELSE 'FAIL' END,
    format('count=%s zero_arg=%s uuid_gone=%s sigs=[%s]',
           v_inbox_cnt, v_inbox_zero_cnt, (v_uuid_oid IS NULL), v_inbox_sigs)
  );

  -- ── 02. Hak EXECUTE pada public.get_user_inbox() ────────────────────────────
  IF v_inbox_oid IS NOT NULL THEN
    v_anon_exec := has_function_privilege('anon', v_inbox_oid, 'EXECUTE');
    v_auth_exec := has_function_privilege('authenticated', v_inbox_oid, 'EXECUTE');
    v_srv_exec := has_function_privilege('service_role', v_inbox_oid, 'EXECUTE');
    SELECT EXISTS (
      SELECT 1
      FROM pg_proc p
      CROSS JOIN LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
      WHERE p.oid = v_inbox_oid
        AND a.grantee = 0
        AND a.privilege_type = 'EXECUTE'
    ) INTO v_public_exec;
  END IF;

  INSERT INTO _probe_200_results VALUES (
    '02_get_user_inbox_privileges_anon_auth_service_role',
    CASE WHEN v_inbox_oid IS NOT NULL
          AND NOT v_anon_exec
          AND NOT v_public_exec
          AND v_auth_exec
          AND v_srv_exec
         THEN 'PASS' ELSE 'FAIL' END,
    format('anon_exec=%s public_exec=%s auth_exec=%s service_role_exec=%s',
           v_anon_exec, v_public_exec, v_auth_exec, v_srv_exec)
  );

  -- ── 03. Regresi get_user_inbox_uuid_anon_idor (4 aktor -> 42883) ────────────
  -- Aktor 1: anon
  PERFORM set_config('request.jwt.claims', json_build_object('role', 'anon')::text, TRUE);
  SET LOCAL ROLE anon;
  BEGIN
    EXECUTE format('SELECT public.get_user_inbox(%L::uuid)', v_owner);
    v_uuid_anon_code := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_uuid_anon_code := SQLSTATE;
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  -- Aktor 2: authenticated pemilik fixture
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    EXECUTE format('SELECT public.get_user_inbox(%L::uuid)', v_owner);
    v_uuid_owner_code := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_uuid_owner_code := SQLSTATE;
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  -- Aktor 3: authenticated pengguna lain mencoba membaca inbox v_owner
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_other, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    EXECUTE format('SELECT public.get_user_inbox(%L::uuid)', v_owner);
    v_uuid_other_code := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_uuid_other_code := SQLSTATE;
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  -- Aktor 4: service_role
  PERFORM set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, TRUE);
  SET LOCAL ROLE service_role;
  BEGIN
    EXECUTE format('SELECT public.get_user_inbox(%L::uuid)', v_owner);
    v_uuid_srv_code := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_uuid_srv_code := SQLSTATE;
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  INSERT INTO _probe_200_results VALUES (
    '03_get_user_inbox_uuid_anon_idor',
    CASE WHEN v_uuid_anon_code = '42883'
          AND v_uuid_owner_code = '42883'
          AND v_uuid_other_code = '42883'
          AND v_uuid_srv_code = '42883'
         THEN 'PASS' ELSE 'FAIL' END,
    format('anon=%s owner=%s other=%s service_role=%s',
           v_uuid_anon_code, v_uuid_owner_code, v_uuid_other_code, v_uuid_srv_code)
  );

  -- ── 04. Regresi get_user_inbox_nol_argumen_ambigu_42725 (matriks 4 aktor) ───
  -- Aktor 1: anon -> 42501
  PERFORM set_config('request.jwt.claims', json_build_object('role', 'anon')::text, TRUE);
  SET LOCAL ROLE anon;
  BEGIN
    v_res := public.get_user_inbox();
    v_zero_anon_code := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_zero_anon_code := SQLSTATE;
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  -- Aktor 2: authenticated v_owner -> hanya inbox milik v_owner
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    v_res := public.get_user_inbox();
    v_zero_owner_ok := (
      jsonb_typeof(v_res) = 'array'
      AND jsonb_array_length(v_res) = 1
      AND v_res->0->>'id' = v_room_owner::text
      AND v_res->0->'lastMessage'->>'id' = v_msg_owner::text
      AND v_res::text NOT LIKE '%' || v_room_other::text || '%'
      AND v_res::text NOT LIKE '%' || v_msg_other::text || '%'
    );
    v_zero_owner_detail := format('OK(len=%s)', jsonb_array_length(v_res));
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
    v_zero_owner_ok := FALSE;
    v_zero_owner_detail := format('ERR(%s)', v_sqlstate);
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  -- Aktor 3: authenticated v_other -> hanya inbox milik v_other (bukan v_owner)
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_other, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    v_res := public.get_user_inbox();
    v_zero_other_ok := (
      jsonb_typeof(v_res) = 'array'
      AND jsonb_array_length(v_res) = 1
      AND v_res->0->>'id' = v_room_other::text
      AND v_res->0->'lastMessage'->>'id' = v_msg_other::text
      AND v_res::text NOT LIKE '%' || v_room_owner::text || '%'
      AND v_res::text NOT LIKE '%' || v_msg_owner::text || '%'
    );
    v_zero_other_detail := format('OK(len=%s)', jsonb_array_length(v_res));
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
    v_zero_other_ok := FALSE;
    v_zero_other_detail := format('ERR(%s)', v_sqlstate);
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  -- Aktor 4: service_role tanpa sub -> 42501 (auth.uid() IS NULL)
  PERFORM set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, TRUE);
  SET LOCAL ROLE service_role;
  BEGIN
    v_res := public.get_user_inbox();
    v_zero_srv_code := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_zero_srv_code := SQLSTATE;
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  INSERT INTO _probe_200_results VALUES (
    '04_get_user_inbox_nol_argumen_ambigu_42725',
    CASE WHEN v_zero_anon_code = '42501'
          AND v_zero_owner_ok
          AND v_zero_other_ok
          AND v_zero_srv_code = '42501'
         THEN 'PASS' ELSE 'FAIL' END,
    format('anon=%s owner=%s other=%s service_role=%s',
           v_zero_anon_code, v_zero_owner_detail, v_zero_other_detail, v_zero_srv_code)
  );

  -- ── 05. Interleaving idempotensi migrasi 200 (bersih & overload yatim) ──────
  -- (a) Keadaan sudah bersih (pasca DROP manual): DROP 2x tetap count = 1
  DROP FUNCTION IF EXISTS public.get_user_inbox(UUID);
  DROP FUNCTION IF EXISTS public.get_user_inbox(UUID);
  SELECT COUNT(*)::INT INTO v_idem_clean_cnt
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'get_user_inbox';

  -- (b) Keadaan overload yatim masih ada: buat sementara, DROP ke-1 & ke-2
  EXECUTE 'CREATE FUNCTION public.get_user_inbox(p_user_id UUID DEFAULT NULL) RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp AS $tmp$ SELECT ''[]''::jsonb; $tmp$';
  SELECT COUNT(*)::INT INTO v_idem_with_orphan_cnt
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'get_user_inbox';

  DROP FUNCTION IF EXISTS public.get_user_inbox(UUID);
  SELECT COUNT(*)::INT INTO v_idem_after_first_drop_cnt
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'get_user_inbox';
  v_idem_uuid_gone := (to_regprocedure('public.get_user_inbox(uuid)') IS NULL);

  DROP FUNCTION IF EXISTS public.get_user_inbox(UUID);
  SELECT COUNT(*)::INT INTO v_idem_after_second_drop_cnt
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'get_user_inbox';

  -- Pastikan resolusi segar nol-argumen pasca DROP tetap berjalan tanpa 42725
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    EXECUTE 'SELECT public.get_user_inbox()' INTO v_res;
    v_idem_call_ok := (
      jsonb_typeof(v_res) = 'array'
      AND jsonb_array_length(v_res) = 1
      AND v_res->0->>'id' = v_room_owner::text
    );
  EXCEPTION WHEN OTHERS THEN
    v_idem_call_ok := FALSE;
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  INSERT INTO _probe_200_results VALUES (
    '05_migration_200_idempotency_clean_and_orphan_states',
    CASE WHEN v_idem_clean_cnt = 1
          AND v_idem_with_orphan_cnt = 2
          AND v_idem_after_first_drop_cnt = 1
          AND v_idem_after_second_drop_cnt = 1
          AND v_idem_uuid_gone
          AND v_idem_call_ok
         THEN 'PASS' ELSE 'FAIL' END,
    format('clean=%s with_orphan=%s after_drop1=%s after_drop2=%s uuid_gone=%s call_ok=%s',
           v_idem_clean_cnt, v_idem_with_orphan_cnt, v_idem_after_first_drop_cnt,
           v_idem_after_second_drop_cnt, v_idem_uuid_gone, v_idem_call_ok)
  );

  -- ── 06. Grant 6 trigger SECURITY DEFINER & public.get_server_time() ─────────
  FOREACH v_sig IN ARRAY v_trig_sigs LOOP
    v_oid := to_regprocedure(v_sig);
    IF v_oid IS NULL THEN
      v_trig_bad_cnt := v_trig_bad_cnt + 1;
      v_trig_bad_list := v_trig_bad_list || v_sig || ' (MISSING); ';
    ELSE
      v_trig_checked := v_trig_checked + 1;
      SELECT EXISTS (
        SELECT 1
        FROM pg_proc p
        CROSS JOIN LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
        WHERE p.oid = v_oid
          AND a.grantee = 0
          AND a.privilege_type = 'EXECUTE'
      ) INTO v_public_exec;

      IF has_function_privilege('anon', v_oid, 'EXECUTE')
         OR has_function_privilege('authenticated', v_oid, 'EXECUTE')
         OR v_public_exec THEN
        v_trig_bad_cnt := v_trig_bad_cnt + 1;
        v_trig_bad_list := v_trig_bad_list || format(
          '%s(pub=%s,anon=%s,auth=%s); ',
          v_sig,
          v_public_exec,
          has_function_privilege('anon', v_oid, 'EXECUTE'),
          has_function_privilege('authenticated', v_oid, 'EXECUTE')
        );
      END IF;
    END IF;
  END LOOP;

  v_gst_oid := to_regprocedure('public.get_server_time()');
  IF v_gst_oid IS NOT NULL THEN
    SELECT EXISTS (
      SELECT 1
      FROM pg_proc p
      CROSS JOIN LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
      WHERE p.oid = v_gst_oid
        AND a.grantee = 0
        AND a.privilege_type = 'EXECUTE'
    ) INTO v_gst_pub_exec;
    v_gst_anon_exec := has_function_privilege('anon', v_gst_oid, 'EXECUTE');
    v_gst_auth_exec := has_function_privilege('authenticated', v_gst_oid, 'EXECUTE');
  END IF;

  INSERT INTO _probe_200_results VALUES (
    '06_trigger_secdef_and_get_server_time_grants',
    CASE WHEN v_trig_checked = 6
          AND v_trig_bad_cnt = 0
          AND v_gst_oid IS NOT NULL
          AND NOT v_gst_pub_exec
          AND v_gst_anon_exec
          AND v_gst_auth_exec
         THEN 'PASS' ELSE 'FAIL' END,
    format('triggers=%s/6 bad=%s gst=(pub=%s anon=%s auth=%s) %s',
           v_trig_checked, v_trig_bad_cnt, v_gst_pub_exec, v_gst_anon_exec,
           v_gst_auth_exec, left(v_trig_bad_list, 200))
  );

  -- ── 07. Audit kelas celah: SEMUA SECURITY DEFINER + anon (tanpa filter trigger)
  FOR v_rec IN
    SELECT
      p.oid,
      p.proname,
      format('public.%s(%s)', p.proname, oidvectortypes(p.proargtypes)) AS sig,
      (p.prorettype = 'trigger'::regtype) AS is_trigger
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.prosecdef = TRUE
      AND has_function_privilege('anon', p.oid, 'EXECUTE')
    ORDER BY p.proname, p.oid
  LOOP
    SELECT EXISTS (
      SELECT 1
      FROM pg_proc p
      CROSS JOIN LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
      WHERE p.oid = v_rec.oid
        AND a.grantee = 0
        AND a.privilege_type = 'EXECUTE'
    ) INTO v_rec_pub_exec;

    v_rec_is_trig := COALESCE(v_rec.is_trigger, FALSE);
    v_allow_idx := array_position(v_allowlist_sigs, v_rec.sig);

    IF v_allow_idx IS NOT NULL THEN
      v_allow_cnt := v_allow_cnt + 1;
      v_scenario_key := format('07_secdef_anon_allowlist_%s_%s', lpad(v_allow_cnt::text, 2, '0'), v_rec.proname);
      INSERT INTO _probe_200_results VALUES (
        v_scenario_key,
        'PASS',
        format('name=%s sig=%s returns_trigger=%s public_exec=%s alasan=[%s]',
               v_rec.proname, v_rec.sig, v_rec_is_trig, v_rec_pub_exec, v_allowlist_reasons[v_allow_idx])
      );
    ELSE
      v_unexpected_cnt := v_unexpected_cnt + 1;
      IF v_rec_is_trig THEN
        v_unexpected_trigger_cnt := v_unexpected_trigger_cnt + 1;
      ELSE
        v_unexpected_callable_cnt := v_unexpected_callable_cnt + 1;
      END IF;
      v_unexpected_list := v_unexpected_list || v_rec.sig || '; ';
      v_scenario_key := format('07_secdef_anon_fail_%s_%s', lpad(v_unexpected_cnt::text, 2, '0'), v_rec.proname);
      INSERT INTO _probe_200_results VALUES (
        v_scenario_key,
        'FAIL',
        format('name=%s sig=%s returns_trigger=%s public_exec=%s status=DI_LUAR_ALLOWLIST',
               v_rec.proname, v_rec.sig, v_rec_is_trig, v_rec_pub_exec)
      );
    END IF;
  END LOOP;

  INSERT INTO _probe_200_results VALUES (
    '07_secdef_anon_di_luar_allowlist',
    CASE WHEN v_unexpected_cnt = 0 THEN 'PASS' ELSE 'FAIL' END,
    format('allowlisted=%s unexpected=%s callable=%s trigger=%s unexpected_sigs=[%s]',
           v_allow_cnt, v_unexpected_cnt, v_unexpected_callable_cnt,
           v_unexpected_trigger_cnt, left(v_unexpected_list, 300))
  );
END;
$$;

SELECT scenario, status, detail
FROM _probe_200_results
ORDER BY scenario;

ROLLBACK;
