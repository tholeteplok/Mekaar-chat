-- ============================================================================
-- MEKAAR 3.0 — Probe Baca-Saja (Read-Only): Validasi Migrasi 197
--   (197_enforce_username_format_and_case_insensitive_lookup.sql)
-- ============================================================================
-- Tujuan:
--   Memvalidasi secara non-destruktif (ZERO mutasi tabel permanen, BEGIN ...
--   ROLLBACK) seluruh komponen Migrasi 197 serta kesehatan data username:
--     01. Audit duplikat lower(username) pada public.profiles (syarat unik CI)
--     02. Inventaris profil legacy di luar aturan 6–30 & maks. 1 pemisah (INFO)
--     03. Fungsi public.guard_username_format() & trigger trg_guard_username_format
--     04. Indeks unik case-insensitive idx_profiles_username_lower_unique
--     05. Fungsi public.handle_new_user() & trigger on_auth_user_created
--     06. Fungsi & grant public.is_username_available(text)
--     07. Uji live baca-saja is_username_available(text) (valid vs invalid)
--     08. Fungsi & grant public.search_public_profiles(text)
--     09. Uji live baca-saja search_public_profiles(text) (unauth, UPPER, @UPPER, %)
--
-- Prasyarat:
--   - Jalankan di Supabase SQL Editor sebagai role postgres / service_role.
--   - Aman dijalankan sebelum maupun sesudah Migrasi 197 (read-only).
-- ============================================================================

BEGIN;

CREATE TEMP TABLE _probe_197_readonly (
  seq SERIAL,
  bagian TEXT NOT NULL,
  skenario TEXT NOT NULL,
  hasil TEXT NOT NULL CHECK (hasil IN ('PASS', 'FAIL', 'INFO')),
  detail TEXT NOT NULL
) ON COMMIT DROP;

DO $probe197$
DECLARE
  -- Audit data profiles
  v_total_profiles INTEGER := 0;
  v_dup_groups INTEGER := 0;
  v_dup_rows INTEGER := 0;
  v_valid_format INTEGER := 0;
  v_has_upper INTEGER := 0;
  v_has_space INTEGER := 0;
  v_has_underscore INTEGER := 0;
  v_has_other_punct INTEGER := 0;
  v_bad_length INTEGER := 0;
  v_bad_sep INTEGER := 0;
  v_null_or_empty INTEGER := 0;

  -- Inspeksi fungsi, trigger, indeks, dan grant
  v_fn_secdef BOOLEAN;
  v_fn_config TEXT[];
  v_fn_src TEXT;
  v_trg_exists BOOLEAN;
  v_trg_enabled TEXT;
  v_trg_timing_ok BOOLEAN;
  v_idx_unique BOOLEAN;
  v_idx_valid BOOLEAN;
  v_idx_def TEXT;

  v_priv_public BOOLEAN;
  v_priv_anon BOOLEAN;
  v_priv_auth BOOLEAN;
  v_priv_service BOOLEAN;

  -- Uji baca-saja is_username_available
  v_avail_upper BOOLEAN;
  v_avail_space BOOLEAN;
  v_avail_under BOOLEAN;
  v_avail_at BOOLEAN;
  v_avail_short5 BOOLEAN;
  v_avail_long31 BOOLEAN;
  v_avail_edge_dot BOOLEAN;
  v_avail_two_sep BOOLEAN;
  v_avail_dots_only BOOLEAN;
  v_avail_empty BOOLEAN;
  v_avail_null BOOLEAN;
  v_avail_valid BOOLEAN;
  v_probe_candidate TEXT;

  -- Uji baca-saja search_public_profiles
  v_sample_id UUID;
  v_sample_username TEXT;
  v_cnt_unauth INTEGER := 0;
  v_cnt_upper INTEGER := 0;
  v_cnt_at_upper INTEGER := 0;
  v_cnt_wildcard INTEGER := 0;
  v_matched_id_upper UUID;
  v_matched_id_at UUID;
BEGIN
  -- --------------------------------------------------------------------------
  -- 01. Audit duplikat lower(username) di public.profiles
  -- --------------------------------------------------------------------------
  BEGIN
    SELECT
      COUNT(*)::INTEGER,
      COALESCE(SUM(cnt), 0)::INTEGER
    INTO v_dup_groups, v_dup_rows
    FROM (
      SELECT lower(username) AS uname_l, COUNT(*) AS cnt
      FROM public.profiles
      WHERE username IS NOT NULL AND trim(username) <> ''
      GROUP BY lower(username)
      HAVING COUNT(*) > 1
    ) d;

    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES (
      '01_data',
      'Tidak ada duplikat lower(username) di public.profiles',
      CASE WHEN v_dup_groups = 0 THEN 'PASS' ELSE 'FAIL' END,
      format('duplicate_groups=%s, affected_rows=%s', v_dup_groups, v_dup_rows)
    );
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES ('01_data', 'Tidak ada duplikat lower(username) di public.profiles', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- 02. Inventaris format username akun eksisting (INFO — non-blocking legacy)
  -- --------------------------------------------------------------------------
  BEGIN
    SELECT
      COUNT(*)::INTEGER,
      COUNT(*) FILTER (
        WHERE length(username) BETWEEN 6 AND 30
          AND username ~ '^[a-z0-9]+([.-][a-z0-9]+)?$'
      )::INTEGER,
      COUNT(*) FILTER (WHERE username IS NULL OR username = '')::INTEGER,
      COUNT(*) FILTER (WHERE username ~ '[A-Z]')::INTEGER,
      COUNT(*) FILTER (WHERE username ~ '[[:space:]]')::INTEGER,
      COUNT(*) FILTER (WHERE username LIKE '%\_%' ESCAPE '\')::INTEGER,
      COUNT(*) FILTER (WHERE username ~ '[^a-zA-Z0-9._[:space:]-]')::INTEGER,
      COUNT(*) FILTER (
        WHERE username IS NOT NULL AND username <> ''
          AND (length(username) < 6 OR length(username) > 30)
      )::INTEGER,
      COUNT(*) FILTER (
        WHERE username IS NOT NULL AND username <> ''
          AND username ~ '^[a-z0-9.-]+$'
          AND username !~ '^[a-z0-9]+([.-][a-z0-9]+)?$'
      )::INTEGER
    INTO
      v_total_profiles,
      v_valid_format,
      v_null_or_empty,
      v_has_upper,
      v_has_space,
      v_has_underscore,
      v_has_other_punct,
      v_bad_length,
      v_bad_sep
    FROM public.profiles;

    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES (
      '02_data',
      'Inventaris profil eksisting vs aturan 6-30 & ^[a-z0-9]+([.-][a-z0-9]+)?$',
      'INFO',
      format(
        'total=%s, sesuai=%s, kosong=%s, huruf_besar=%s, spasi=%s, underscore=%s, tanda_baca_lain=%s, panjang_di_luar_6_30=%s, pemisah_pinggir_atau_ganda=%s',
        v_total_profiles, v_valid_format, v_null_or_empty,
        v_has_upper, v_has_space, v_has_underscore, v_has_other_punct,
        v_bad_length, v_bad_sep
      )
    );
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES ('02_data', 'Inventaris profil eksisting vs aturan 6-30 & ^[a-z0-9]+([.-][a-z0-9]+)?$', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- 03. Fungsi public.guard_username_format() & trigger trg_guard_username_format
  -- --------------------------------------------------------------------------
  BEGIN
    SELECT p.prosecdef, p.proconfig, pg_get_functiondef(p.oid)
    INTO v_fn_secdef, v_fn_config, v_fn_src
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'guard_username_format' AND p.pronargs = 0;

    SELECT
      TRUE,
      t.tgenabled::TEXT,
      ((t.tgtype & 2) <> 0 AND (t.tgtype & 4) <> 0 AND (t.tgtype & 16) <> 0)
    INTO v_trg_exists, v_trg_enabled, v_trg_timing_ok
    FROM pg_trigger t
    JOIN pg_class c ON c.oid = t.tgrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND c.relname = 'profiles'
      AND t.tgname = 'trg_guard_username_format'
      AND NOT t.tgisinternal;

    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES (
      '03_trigger',
      'guard_username_format() & trg_guard_username_format aktif (6-30, maks 1 pemisah)',
      CASE WHEN COALESCE(v_fn_secdef, FALSE)
            AND COALESCE(array_to_string(v_fn_config, ','), '') ~ 'search_path=.*public.*pg_temp'
            AND COALESCE(v_fn_src, '') LIKE '%^[a-z0-9]+([.-][a-z0-9]+)?$%'
            AND COALESCE(v_fn_src, '') LIKE '%length(NEW.username) < 6%'
            AND COALESCE(v_fn_src, '') LIKE '%length(NEW.username) > 30%'
            AND COALESCE(v_fn_src, '') LIKE '%IS NOT DISTINCT FROM OLD.username%'
            AND COALESCE(v_trg_exists, FALSE)
            AND COALESCE(v_trg_enabled, 'D') <> 'D'
            AND COALESCE(v_trg_timing_ok, FALSE)
           THEN 'PASS' ELSE 'FAIL' END,
      format(
        'secdef=%s, config=%s, trg_exists=%s, enabled=%s, before_ins_upd=%s',
        v_fn_secdef, COALESCE(array_to_string(v_fn_config, ','), '<none>'),
        COALESCE(v_trg_exists, FALSE), COALESCE(v_trg_enabled, '<none>'),
        COALESCE(v_trg_timing_ok, FALSE)
      )
    );
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES ('03_trigger', 'guard_username_format() & trg_guard_username_format aktif (6-30, maks 1 pemisah)', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- 04. Indeks unik case-insensitive idx_profiles_username_lower_unique
  -- --------------------------------------------------------------------------
  BEGIN
    SELECT i.indisunique, i.indisvalid, pg_get_indexdef(i.indexrelid)
    INTO v_idx_unique, v_idx_valid, v_idx_def
    FROM pg_index i
    JOIN pg_class ic ON ic.oid = i.indexrelid
    JOIN pg_class tc ON tc.oid = i.indrelid
    JOIN pg_namespace n ON n.oid = tc.relnamespace
    WHERE n.nspname = 'public'
      AND tc.relname = 'profiles'
      AND ic.relname = 'idx_profiles_username_lower_unique';

    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES (
      '04_index',
      'Indeks unik case-insensitive idx_profiles_username_lower_unique valid',
      CASE WHEN COALESCE(v_idx_unique, FALSE)
            AND COALESCE(v_idx_valid, FALSE)
            AND lower(COALESCE(v_idx_def, '')) LIKE '%lower(username)%'
           THEN 'PASS' ELSE 'FAIL' END,
      format(
        'unique=%s, valid=%s, def=%s',
        COALESCE(v_idx_unique, FALSE),
        COALESCE(v_idx_valid, FALSE),
        COALESCE(v_idx_def, '<tidak ditemukan>')
      )
    );
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES ('04_index', 'Indeks unik case-insensitive idx_profiles_username_lower_unique valid', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- 05. Fungsi public.handle_new_user() & trigger on_auth_user_created
  -- --------------------------------------------------------------------------
  BEGIN
    v_fn_secdef := NULL;
    v_fn_config := NULL;
    v_fn_src := NULL;
    v_trg_exists := FALSE;
    v_trg_enabled := NULL;

    SELECT p.prosecdef, p.proconfig, pg_get_functiondef(p.oid)
    INTO v_fn_secdef, v_fn_config, v_fn_src
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'handle_new_user' AND p.pronargs = 0;

    SELECT TRUE, t.tgenabled::TEXT
    INTO v_trg_exists, v_trg_enabled
    FROM pg_trigger t
    JOIN pg_class c ON c.oid = t.tgrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'auth'
      AND c.relname = 'users'
      AND t.tgname = 'on_auth_user_created'
      AND NOT t.tgisinternal;

    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES (
      '05_handle_new_user',
      'handle_new_user() punya sanitasi pemisah, ambang <6, loop sufiks, & tombstone check',
      CASE WHEN COALESCE(v_fn_secdef, FALSE)
            AND COALESCE(array_to_string(v_fn_config, ','), '') ~ 'search_path=.*public.*pg_temp'
            AND COALESCE(v_fn_src, '') LIKE '%[^a-z0-9.-]%'
            AND COALESCE(v_fn_src, '') LIKE '%length(v_raw) < 6%'
            AND COALESCE(v_fn_src, '') LIKE '%deleted_username_tombstones%'
            AND COALESCE(v_fn_src, '') LIKE '%unique_violation%'
            AND COALESCE(v_trg_exists, FALSE)
            AND COALESCE(v_trg_enabled, 'D') <> 'D'
           THEN 'PASS' ELSE 'FAIL' END,
      format(
        'secdef=%s, config=%s, trg_exists=%s, enabled=%s',
        v_fn_secdef, COALESCE(array_to_string(v_fn_config, ','), '<none>'),
        COALESCE(v_trg_exists, FALSE), COALESCE(v_trg_enabled, '<none>')
      )
    );
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES ('05_handle_new_user', 'handle_new_user() punya sanitasi pemisah, ambang <6, loop sufiks, & tombstone check', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- 06. Fungsi & grant public.is_username_available(text)
  -- --------------------------------------------------------------------------
  BEGIN
    v_fn_secdef := NULL;
    v_fn_config := NULL;
    v_fn_src := NULL;

    SELECT p.prosecdef, p.proconfig, pg_get_functiondef(p.oid)
    INTO v_fn_secdef, v_fn_config, v_fn_src
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'is_username_available'
      AND pg_get_function_identity_arguments(p.oid) = 'p_username text';

    v_priv_public  := has_function_privilege('public', 'public.is_username_available(text)', 'EXECUTE');
    v_priv_anon    := has_function_privilege('anon', 'public.is_username_available(text)', 'EXECUTE');
    v_priv_auth    := has_function_privilege('authenticated', 'public.is_username_available(text)', 'EXECUTE');
    v_priv_service := has_function_privilege('service_role', 'public.is_username_available(text)', 'EXECUTE');

    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES (
      '06_avail_schema',
      'is_username_available(text) memeriksa 6-30 + maks 1 pemisah + tombstone & grant tepat',
      CASE WHEN COALESCE(v_fn_secdef, FALSE)
            AND COALESCE(array_to_string(v_fn_config, ','), '') ~ 'search_path=.*public.*pg_temp'
            AND COALESCE(v_fn_src, '') LIKE '%^[a-z0-9]+([.-][a-z0-9]+)?$%'
            AND COALESCE(v_fn_src, '') LIKE '%length(p_username) < 6%'
            AND COALESCE(v_fn_src, '') LIKE '%deleted_username_tombstones%'
            AND NOT v_priv_public AND v_priv_anon AND v_priv_auth AND v_priv_service
           THEN 'PASS' ELSE 'FAIL' END,
      format(
        'secdef=%s, public=%s, anon=%s, auth=%s, service=%s',
        v_fn_secdef, v_priv_public, v_priv_anon, v_priv_auth, v_priv_service
      )
    );
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES ('06_avail_schema', 'is_username_available(text) memeriksa 6-30 + maks 1 pemisah + tombstone & grant tepat', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- 07. Uji live baca-saja is_username_available(text)
  -- --------------------------------------------------------------------------
  BEGIN
    v_probe_candidate := 'probe197.' || substr(md5(random()::text), 1, 8);

    v_avail_upper     := public.is_username_available('Budi.01');
    v_avail_space     := public.is_username_available('budi 01');
    v_avail_under     := public.is_username_available('budi_01');
    v_avail_at        := public.is_username_available('budi@01');
    v_avail_short5    := public.is_username_available('abcde');
    v_avail_long31    := public.is_username_available(repeat('a', 31));
    v_avail_edge_dot  := public.is_username_available('.abcde');
    v_avail_two_sep   := public.is_username_available('alex.id-x');
    v_avail_dots_only := public.is_username_available('......');
    v_avail_empty     := public.is_username_available('');
    v_avail_null      := public.is_username_available(NULL);
    v_avail_valid     := public.is_username_available(v_probe_candidate);

    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES (
      '07_avail_live',
      'is_username_available(text) menolak format invalid dan menerima kandidat valid',
      CASE WHEN NOT v_avail_upper
            AND NOT v_avail_space
            AND NOT v_avail_under
            AND NOT v_avail_at
            AND NOT v_avail_short5
            AND NOT v_avail_long31
            AND NOT v_avail_edge_dot
            AND NOT v_avail_two_sep
            AND NOT v_avail_dots_only
            AND NOT v_avail_empty
            AND NOT v_avail_null
            AND v_avail_valid
           THEN 'PASS' ELSE 'FAIL' END,
      format(
        'upper=%s, space=%s, under=%s, at=%s, short5=%s, long31=%s, edge=%s, two_sep=%s, dots=%s, empty=%s, null=%s, valid(%s)=%s',
        v_avail_upper, v_avail_space, v_avail_under, v_avail_at,
        v_avail_short5, v_avail_long31, v_avail_edge_dot, v_avail_two_sep,
        v_avail_dots_only, v_avail_empty, v_avail_null,
        v_probe_candidate, v_avail_valid
      )
    );
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES ('07_avail_live', 'is_username_available(text) menolak format invalid dan menerima kandidat valid', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- 08. Fungsi & grant public.search_public_profiles(text)
  -- --------------------------------------------------------------------------
  BEGIN
    v_fn_secdef := NULL;
    v_fn_config := NULL;
    v_fn_src := NULL;

    SELECT p.prosecdef, p.proconfig, pg_get_functiondef(p.oid)
    INTO v_fn_secdef, v_fn_config, v_fn_src
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'search_public_profiles'
      AND pg_get_function_identity_arguments(p.oid) = 'search_query text';

    v_priv_public := has_function_privilege('public', 'public.search_public_profiles(text)', 'EXECUTE');
    v_priv_anon   := has_function_privilege('anon', 'public.search_public_profiles(text)', 'EXECUTE');
    v_priv_auth   := has_function_privilege('authenticated', 'public.search_public_profiles(text)', 'EXECUTE');

    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES (
      '08_search_schema',
      'search_public_profiles(text) case-insensitive + strip @ & hanya authenticated',
      CASE WHEN COALESCE(v_fn_secdef, FALSE)
            AND COALESCE(array_to_string(v_fn_config, ','), '') ~ 'search_path=.*public.*pg_temp'
            AND lower(COALESCE(v_fn_src, '')) LIKE '%lower(p.username) = v_clean%'
            AND lower(COALESCE(v_fn_src, '')) LIKE '%leading ''@''%'
            AND NOT v_priv_public AND NOT v_priv_anon AND v_priv_auth
           THEN 'PASS' ELSE 'FAIL' END,
      format(
        'secdef=%s, public=%s, anon=%s, auth=%s',
        v_fn_secdef, v_priv_public, v_priv_anon, v_priv_auth
      )
    );
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES ('08_search_schema', 'search_public_profiles(text) case-insensitive + strip @ & hanya authenticated', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- 09. Uji live baca-saja search_public_profiles(text)
  -- --------------------------------------------------------------------------
  BEGIN
    SELECT p.id, p.username
    INTO v_sample_id, v_sample_username
    FROM public.profiles p
    WHERE p.username IS NOT NULL AND length(trim(p.username)) >= 3
    ORDER BY p.created_at DESC NULLS LAST
    LIMIT 1;

    IF v_sample_id IS NULL THEN
      INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
      VALUES (
        '09_search_live',
        'search_public_profiles(text) baca-saja (unauth, UPPER, @UPPER, wildcard %)',
        'INFO',
        'Tidak ada baris profil sampel di public.profiles untuk uji lookup'
      );
    ELSE
      -- (a) Tanpa JWT (unauthenticated) -> harus 0 baris
      PERFORM set_config('request.jwt.claims', '{}', TRUE);
      PERFORM set_config('request.jwt.claim.sub', '', TRUE);
      SELECT COUNT(*)::INTEGER INTO v_cnt_unauth
      FROM public.search_public_profiles(v_sample_username);

      -- (b) Sebagai authenticated (transaksi lokal saja, di-ROLLBACK)
      PERFORM set_config(
        'request.jwt.claims',
        json_build_object('sub', v_sample_id::TEXT, 'role', 'authenticated')::TEXT,
        TRUE
      );
      PERFORM set_config('request.jwt.claim.sub', v_sample_id::TEXT, TRUE);

      SELECT COUNT(*)::INTEGER, (array_agg(id))[1]
      INTO v_cnt_upper, v_matched_id_upper
      FROM public.search_public_profiles(upper(v_sample_username));

      SELECT COUNT(*)::INTEGER, (array_agg(id))[1]
      INTO v_cnt_at_upper, v_matched_id_at
      FROM public.search_public_profiles('  @' || upper(v_sample_username) || '  ');

      SELECT COUNT(*)::INTEGER
      INTO v_cnt_wildcard
      FROM public.search_public_profiles('%%');

      INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
      VALUES (
        '09_search_live',
        'search_public_profiles(text) baca-saja (unauth=0, UPPER=1, @UPPER=1, %%=0)',
        CASE WHEN v_cnt_unauth = 0
              AND v_cnt_upper = 1 AND v_matched_id_upper = v_sample_id
              AND v_cnt_at_upper = 1 AND v_matched_id_at = v_sample_id
              AND v_cnt_wildcard = 0
             THEN 'PASS' ELSE 'FAIL' END,
        format(
          'unauth=%s, upper=%s(id_match=%s), at_upper=%s(id_match=%s), wildcard=%s',
          v_cnt_unauth,
          v_cnt_upper, (v_matched_id_upper = v_sample_id),
          v_cnt_at_upper, (v_matched_id_at = v_sample_id),
          v_cnt_wildcard
        )
      );
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_197_readonly (bagian, skenario, hasil, detail)
    VALUES ('09_search_live', 'search_public_profiles(text) baca-saja (unauth=0, UPPER=1, @UPPER=1, %%=0)', 'FAIL', SQLERRM);
  END;
END;
$probe197$;

SELECT seq, bagian, skenario, hasil, detail
FROM _probe_197_readonly
ORDER BY seq;

ROLLBACK;
