-- Probe SQL 161: Verifikasi pensiun `is_vaulted` & `vault_slot` dari cloud.
-- Tempel langsung ke Supabase SQL Editor setelah menjalankan migrasi 161.
-- Aman dijalankan berulang kali (BEGIN ... ROLLBACK).

BEGIN;

CREATE TEMP TABLE _probe_results (
  skenario TEXT NOT NULL,
  hasil TEXT NOT NULL,
  detail TEXT NOT NULL
);

DO $$
DECLARE
  v_col_count INT;
  v_view_col_count INT;
  v_fn_count INT;
  v_idx_count INT;
  v_sec_invoker BOOLEAN;
  v_anon_denied BOOLEAN := FALSE;
BEGIN
  -- 1. Kolom `is_vaulted` & `vault_slot` sudah hilang dari `public.user_contacts`
  SELECT COUNT(*) INTO v_col_count
  FROM information_schema.columns
  WHERE table_schema = 'public'
    AND table_name = 'user_contacts'
    AND column_name IN ('is_vaulted', 'vault_slot');

  INSERT INTO _probe_results VALUES (
    'columns_dropped_from_user_contacts',
    CASE WHEN v_col_count = 0 THEN 'PASS' ELSE 'FAIL' END,
    'remaining_columns=' || v_col_count
  );

  -- 2. View `public.user_contacts_view` tidak memuat `is_vaulted` / `vault_slot` dan security_invoker = true
  SELECT COUNT(*) INTO v_view_col_count
  FROM information_schema.columns
  WHERE table_schema = 'public'
    AND table_name = 'user_contacts_view'
    AND column_name IN ('is_vaulted', 'vault_slot');

  SELECT COALESCE((
    SELECT 'security_invoker=true' = ANY(c.reloptions)
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relname = 'user_contacts_view'
  ), FALSE) INTO v_sec_invoker;

  INSERT INTO _probe_results VALUES (
    'user_contacts_view_clean_and_invoker',
    CASE WHEN v_view_col_count = 0 AND v_sec_invoker THEN 'PASS' ELSE 'FAIL' END,
    'view_cols=' || v_view_col_count || ', security_invoker=' || v_sec_invoker
  );

  -- 3. Kedua overload `set_contact_vault_status` & `delete_vault_slot` sudah hilang
  SELECT COUNT(*) INTO v_fn_count
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN ('set_contact_vault_status', 'delete_vault_slot');

  INSERT INTO _probe_results VALUES (
    'vault_flag_rpcs_dropped',
    CASE WHEN v_fn_count = 0 THEN 'PASS' ELSE 'FAIL' END,
    'remaining_functions=' || v_fn_count
  );

  -- 4. Index `idx_user_contacts_user_vaulted` & `idx_user_contacts_vault_slot` sudah hilang
  SELECT COUNT(*) INTO v_idx_count
  FROM pg_indexes
  WHERE schemaname = 'public'
    AND indexname IN ('idx_user_contacts_user_vaulted', 'idx_user_contacts_vault_slot');

  INSERT INTO _probe_results VALUES (
    'vault_flag_indexes_dropped',
    CASE WHEN v_idx_count = 0 THEN 'PASS' ELSE 'FAIL' END,
    'remaining_indexes=' || v_idx_count
  );

  -- 5. `anon` tetap ditolak SELECT pada `public.user_contacts_view`
  SELECT NOT has_table_privilege('anon', 'public.user_contacts_view', 'SELECT')
  INTO v_anon_denied;

  INSERT INTO _probe_results VALUES (
    'anon_denied_select_user_contacts_view',
    CASE WHEN v_anon_denied THEN 'PASS' ELSE 'FAIL' END,
    'anon_denied=' || v_anon_denied
  );
END $$;

SELECT skenario, hasil, detail FROM _probe_results;

ROLLBACK;
