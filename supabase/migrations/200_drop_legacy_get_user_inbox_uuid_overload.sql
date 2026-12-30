-- ==============================================================================
-- Migration: 200_drop_legacy_get_user_inbox_uuid_overload.sql
--
-- Menutup overload yatim berargumen UUID pada public.get_user_inbox
-- (SECURITY DEFINER, anon_exec = true) yang berasal dari luar riwayat migrasi
-- repositori (01..199) dan memicu galat ambiguitas 42725 pada panggilan
-- nol-argumen sekaligus celah IDOR lintas pengguna untuk role anon.
--
-- Status mitigasi & sifat migrasi:
--   - Mitigasi darurat DROP FUNCTION IF EXISTS untuk overload UUID yatim sudah
--     dijalankan manual dan berhasil di DB live oleh pemilik repo sebelum
--     berkas migrasi ini dibuat.
--   - Migrasi ini bersifat idempoten penuh: aman dijalankan sesudah penghapusan
--     manual maupun dijalankan ulang dua kali berturut-turut, serta tidak
--     menghapus objek turunan secara otomatis.
--
-- Keputusan pemilik repo pasca laporan blind spot pra-kode:
--   - Cabut EXECUTE dari PUBLIC, anon, dan authenticated pada 6 fungsi trigger
--     SECURITY DEFINER yang belum memiliki pencabutan eksplisit di riwayat
--     migrasi 01..199 (guard_announcement_mode_messages,
--     guard_permanent_username, guard_trip_permissions_update,
--     guard_tombstoned_username, clear_pinned_message_on_delete,
--     guard_username_format).
--   - Cabut EXECUTE dari PUBLIC pada public.get_server_time() sambil
--     mempertahankan hak EXECUTE untuk anon dan authenticated (sinkronisasi
--     waktu UTC lockout PIN pra-login).
-- ==============================================================================

BEGIN;

-- ── 1. Hapus overload yatim berargumen UUID secara idempoten ─────────────────
DROP FUNCTION IF EXISTS public.get_user_inbox(UUID);

-- ── 2. Audit wajib: hanya tersisa tepat 1 fungsi nol-argumen ─────────────────
DO $$
DECLARE
  v_count INTEGER := 0;
  v_zero_arg_count INTEGER := 0;
  v_sigs TEXT := '';
BEGIN
  SELECT
    COUNT(*)::INTEGER,
    COUNT(*) FILTER (
      WHERE p.pronargs = 0
        AND pg_get_function_identity_arguments(p.oid) = ''
    )::INTEGER,
    COALESCE(string_agg(p.oid::regprocedure::text, ', ' ORDER BY p.oid), '')
  INTO v_count, v_zero_arg_count, v_sigs
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname = 'get_user_inbox';

  IF v_count <> 1 OR v_zero_arg_count <> 1 THEN
    RAISE EXCEPTION 'Audit migrasi 200 gagal: diharapkan tepat 1 fungsi public.get_user_inbox() nol-argumen, ditemukan % fungsi [%].',
      v_count, v_sigs
      USING ERRCODE = 'P0001';
  END IF;
END $$;

-- ── 3. Penegasan ulang ACL public.get_user_inbox() (service_role tidak dicabut)
REVOKE ALL ON FUNCTION public.get_user_inbox() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_user_inbox() TO authenticated;

-- ── 4. Cabut EXECUTE PUBLIC, anon, authenticated pada 6 fungsi trigger SECDEF
DO $$
DECLARE
  v_sig TEXT;
  v_trigger_sigs TEXT[] := ARRAY[
    'public.guard_announcement_mode_messages()',
    'public.guard_permanent_username()',
    'public.guard_trip_permissions_update()',
    'public.guard_tombstoned_username()',
    'public.clear_pinned_message_on_delete()',
    'public.guard_username_format()'
  ];
BEGIN
  FOREACH v_sig IN ARRAY v_trigger_sigs LOOP
    IF to_regprocedure(v_sig) IS NOT NULL THEN
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', v_sig);
    END IF;
  END LOOP;
END $$;

-- ── 5. Cabut PUBLIC dari public.get_server_time(), pertahankan anon & auth ───
REVOKE ALL ON FUNCTION public.get_server_time() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_server_time() TO anon, authenticated;

COMMIT;
