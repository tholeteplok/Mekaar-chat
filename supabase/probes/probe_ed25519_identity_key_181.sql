-- ==============================================================================
-- Probe SQL Live: Migrasi 181 (GRANT UPDATE profiles.ed25519_identity_key)
--
-- Aman dijalankan di Supabase SQL Editor atau `psql` sesudah migrasi 181
-- diterapkan. Seluruh mutasi uji dibungkus BEGIN ... ROLLBACK.
-- ==============================================================================

BEGIN;

CREATE TEMP TABLE _probe_results (
  scenario TEXT NOT NULL,
  status TEXT NOT NULL,
  detail TEXT NOT NULL
) ON COMMIT DROP;

GRANT INSERT, SELECT ON _probe_results TO authenticated;

DO $$
DECLARE
  v_user1      UUID := gen_random_uuid();
  v_user2      UUID := gen_random_uuid();
  v_pub        TEXT := encode(convert_to(repeat('K', 32), 'UTF8'), 'base64');
  v_has_grant  BOOLEAN;
  v_read_pub   TEXT;
  v_err_priv   TEXT;
  v_other_rows INT := -1;
BEGIN
  -- 01: Cek column privilege UPDATE untuk authenticated
  SELECT has_column_privilege(
    'authenticated',
    'public.profiles',
    'ed25519_identity_key',
    'UPDATE'
  ) INTO v_has_grant;

  INSERT INTO _probe_results VALUES (
    '01_column_privilege_granted',
    CASE WHEN v_has_grant THEN 'PASS' ELSE 'FAIL' END,
    'has_update_grant=' || COALESCE(v_has_grant::TEXT, 'null')
  );

  -- Seed 2 user uji
  INSERT INTO auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at
  ) VALUES
    (v_user1, 'authenticated', 'authenticated', 'ed181_1_' || v_user1::TEXT || '@example.test', '', NOW(), NOW(), NOW()),
    (v_user2, 'authenticated', 'authenticated', 'ed181_2_' || v_user2::TEXT || '@example.test', '', NOW(), NOW(), NOW())
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.profiles (id, username, email, pin_hash) VALUES
    (v_user1, 'ed181_1_' || left(v_user1::TEXT, 8), 'ed181_1_' || v_user1::TEXT || '@example.test', repeat('0', 64)),
    (v_user2, 'ed181_2_' || left(v_user2::TEXT, 8), 'ed181_2_' || v_user2::TEXT || '@example.test', repeat('0', 64))
  ON CONFLICT (id) DO NOTHING;

  -- Beralih ke role authenticated sebagai v_user1
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_user1, 'role', 'authenticated')::TEXT, true);
  SET LOCAL ROLE authenticated;

  -- 02: Update ed25519_identity_key sendiri lolos & terbaca lewat public_profiles
  UPDATE public.profiles
  SET ed25519_identity_key = v_pub
  WHERE id = v_user1;

  SELECT ed25519_identity_key INTO v_read_pub
  FROM public.public_profiles
  WHERE id = v_user1;

  INSERT INTO _probe_results VALUES (
    '02_authenticated_can_update_own_ed25519_and_read_via_public_profiles',
    CASE WHEN v_read_pub = v_pub THEN 'PASS' ELSE 'FAIL' END,
    'matches=' || (v_read_pub = v_pub)::TEXT
  );

  -- 03: Kolom istimewa (is_admin) tetap ditolak 42501
  BEGIN
    UPDATE public.profiles SET is_admin = TRUE WHERE id = v_user1;
    v_err_priv := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    v_err_priv := SQLSTATE;
  END;

  INSERT INTO _probe_results VALUES (
    '03_privileged_column_still_denied',
    CASE WHEN v_err_priv = '42501' THEN 'PASS' ELSE 'FAIL' END,
    'sqlstate=' || v_err_priv
  );

  -- 04: Update ed25519_identity_key milik user lain terblokir RLS (0 baris)
  UPDATE public.profiles
  SET ed25519_identity_key = 'hacked'
  WHERE id = v_user2;
  GET DIAGNOSTICS v_other_rows = ROW_COUNT;

  INSERT INTO _probe_results VALUES (
    '04_other_user_profile_update_blocked',
    CASE WHEN v_other_rows = 0 THEN 'PASS' ELSE 'FAIL' END,
    'updated_rows=' || v_other_rows::TEXT
  );

  RESET ROLE;
END;
$$;

SELECT scenario, status, detail FROM _probe_results ORDER BY scenario;

ROLLBACK;
