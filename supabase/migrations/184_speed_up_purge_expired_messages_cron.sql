-- ==============================================================================
-- Migration: 184_speed_up_purge_expired_messages_cron.sql
--
-- Mempercepat jadwal pg_cron `purge_expired_messages_job` dari */15 * * * *
-- menjadi */1 * * * * (tiap 1 menit) sebagai jaring pengaman server saat kedua
-- perangkat sedang offline/tertutup (durasi eksekusi aktual ~50ms).
--
-- Catatan keamanan (AP-09 Migrasi 143 tetap utuh):
-- - TIDAK melonggarkan REVOKE EXECUTE public.purge_expired_messages() dari
--   PUBLIC, anon, dan authenticated.
-- ==============================================================================

BEGIN;

DO $$
DECLARE
  v_job_id BIGINT;
BEGIN
  IF to_regclass('cron.job') IS NULL THEN
    RAISE NOTICE 'cron.job tidak tersedia; skip penyesuaian jadwal purge_expired_messages_job.';
    RETURN;
  END IF;

  SELECT jobid
  INTO v_job_id
  FROM cron.job
  WHERE jobname = 'purge_expired_messages_job'
  LIMIT 1;

  IF v_job_id IS NOT NULL THEN
    IF to_regprocedure('cron.alter_job(bigint,text,text,text,text,boolean)') IS NOT NULL THEN
      PERFORM cron.alter_job(
        v_job_id,
        schedule => '*/1 * * * *',
        command => $command$SELECT public.purge_expired_messages();$command$,
        active => TRUE
      );
    ELSIF to_regprocedure('cron.unschedule(bigint)') IS NOT NULL
      AND to_regprocedure('cron.schedule(text,text,text)') IS NOT NULL THEN
      PERFORM cron.unschedule(v_job_id);
      PERFORM cron.schedule(
        'purge_expired_messages_job',
        '*/1 * * * *',
        $command$SELECT public.purge_expired_messages();$command$
      );
    END IF;
  ELSIF to_regprocedure('cron.schedule(text,text,text)') IS NOT NULL THEN
    PERFORM cron.schedule(
      'purge_expired_messages_job',
      '*/1 * * * *',
      $command$SELECT public.purge_expired_messages();$command$
    );
  END IF;
END;
$$;

COMMIT;
