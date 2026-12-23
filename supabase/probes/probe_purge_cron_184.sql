-- ==============================================================================
-- Probe SQL Read-Only: Migrasi 184 (pg_cron purge_expired_messages_job 1 menit)
--
-- Prasyarat: Migrasi 143 dan 184 sudah diterapkan di database target.
-- Aman dijalankan di Supabase SQL Editor (hanya membaca katalog).
-- ==============================================================================

SELECT
  '01_cron_job_every_minute' AS scenario,
  CASE
    WHEN EXISTS (
      SELECT 1
      FROM cron.job
      WHERE jobname = 'purge_expired_messages_job'
        AND active = TRUE
        AND schedule = '*/1 * * * *'
    )
    THEN 'PASS' ELSE 'FAIL'
  END AS status,
  COALESCE(
    (
      SELECT format('schedule=%s active=%s', schedule, active)
      FROM cron.job
      WHERE jobname = 'purge_expired_messages_job'
      LIMIT 1
    ),
    'missing'
  ) AS detail

UNION ALL

SELECT
  '02_purge_rpc_still_locked_from_authenticated' AS scenario,
  CASE
    WHEN has_function_privilege(
      'authenticated',
      'public.purge_expired_messages()',
      'EXECUTE'
    ) = FALSE
    THEN 'PASS' ELSE 'FAIL'
  END AS status,
  format(
    'auth_exec=%s',
    has_function_privilege(
      'authenticated',
      'public.purge_expired_messages()',
      'EXECUTE'
    )
  ) AS detail

UNION ALL

SELECT
  '03_execute_room_scheduled_wipe_callable_by_authenticated' AS scenario,
  CASE
    WHEN has_function_privilege(
      'authenticated',
      'public.execute_room_scheduled_wipe(uuid)',
      'EXECUTE'
    ) = TRUE
    THEN 'PASS' ELSE 'FAIL'
  END AS status,
  format(
    'auth_exec=%s',
    has_function_privilege(
      'authenticated',
      'public.execute_room_scheduled_wipe(uuid)',
      'EXECUTE'
    )
  ) AS detail;
