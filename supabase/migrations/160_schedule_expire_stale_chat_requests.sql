-- ============================================================================
-- MEKAAR Migration 160: Penjadwalan pg_cron + REVOKE Lengkap expire_stale_chat_requests
-- ============================================================================
-- Migrasi koreksi untuk Migrasi 159 (tanpa mengubah 159):
--   1. REVOKE ALL ON FUNCTION public.expire_stale_chat_requests() FROM PUBLIC, anon, authenticated;
--      GRANT EXECUTE ... TO service_role (pola DR-01).
--   2. Penjadwalan pg_cron idempoten pola Migrasi 154 untuk job
--      `expire_stale_chat_requests_job`:
--        - schedule = '17 * * * *'
--        - command  = 'SELECT public.expire_stale_chat_requests();'
--        - active   = true
--        - username IN ('postgres', 'supabase_admin')
--   3. Gagal keras (RAISE EXCEPTION) bila cron.job tidak tersedia atau hasil
--      rekonsiliasi tetap menyimpang.
-- ============================================================================

BEGIN;

REVOKE ALL ON FUNCTION public.expire_stale_chat_requests() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.expire_stale_chat_requests() TO service_role;

DO $cron_assert$
DECLARE
  v_job RECORD;
  v_expected_schedule CONSTANT TEXT := '17 * * * *';
  v_expected_command  CONSTANT TEXT := 'SELECT public.expire_stale_chat_requests();';
BEGIN
  IF EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pg_cron') THEN
    CREATE EXTENSION IF NOT EXISTS pg_cron;
  END IF;

  IF to_regclass('cron.job') IS NULL THEN
    RAISE EXCEPTION 'MIGRASI 160 ASSERT GAGAL: tabel cron.job tidak tersedia di instance target.';
  END IF;

  SELECT jobid, jobname, schedule, command, active, username
  INTO v_job
  FROM cron.job
  WHERE jobname = 'expire_stale_chat_requests_job'
  LIMIT 1;

  IF NOT FOUND THEN
    IF to_regprocedure('cron.schedule(text,text,text)') IS NOT NULL THEN
      PERFORM cron.schedule(
        'expire_stale_chat_requests_job',
        v_expected_schedule,
        v_expected_command
      );
    ELSE
      INSERT INTO cron.job (jobname, schedule, command, username, active)
      VALUES (
        'expire_stale_chat_requests_job',
        v_expected_schedule,
        v_expected_command,
        'postgres',
        true
      );
    END IF;
  ELSIF v_job.active IS DISTINCT FROM true
        OR v_job.schedule IS DISTINCT FROM v_expected_schedule
        OR v_job.command IS DISTINCT FROM v_expected_command
        OR COALESCE(v_job.username, '') NOT IN ('postgres', 'supabase_admin') THEN
    UPDATE cron.job
    SET schedule = v_expected_schedule,
        command = v_expected_command,
        username = CASE
          WHEN COALESCE(username, '') IN ('postgres', 'supabase_admin') THEN username
          ELSE 'postgres'
        END,
        active = true
    WHERE jobid = v_job.jobid;
  END IF;

  SELECT jobid, jobname, schedule, command, active, username
  INTO v_job
  FROM cron.job
  WHERE jobname = 'expire_stale_chat_requests_job'
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'MIGRASI 160 ASSERT GAGAL: job expire_stale_chat_requests_job tetap tidak ditemukan di cron.job.';
  END IF;

  IF v_job.active IS NOT TRUE
     OR v_job.schedule IS DISTINCT FROM v_expected_schedule
     OR v_job.command IS DISTINCT FROM v_expected_command
     OR COALESCE(v_job.username, '') NOT IN ('postgres', 'supabase_admin') THEN
    RAISE EXCEPTION 'MIGRASI 160 ASSERT GAGAL: job expire_stale_chat_requests_job menyimpang (active=%, schedule=%, command=%, username=%).',
      v_job.active, v_job.schedule, v_job.command, v_job.username;
  END IF;
END
$cron_assert$;

COMMIT;
