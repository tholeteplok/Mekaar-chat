-- ============================================================================
-- MEKAAR 2.0 — Probe Baca-Saja Live Prasyarat B-4 & B-8 (12 Des 2026)
-- ============================================================================
-- Tujuan:
--   Probe non-destruktif (hanya baca, BEGIN ... ROLLBACK) untuk memeriksa:
--     1. B-4: Apakah ada akun Google-only pada auth.identities dengan
--        auth.users.email IS NULL serta bentuk identity_data.sub vs id.
--     2. B-8: Pemilik cron.job.username & status eksekusi terakhir
--        purge_anonymized_user_reports_job agar allowlist session_user
--        pada fungsi purge tidak mematikan cron live.
--
-- Prasyarat:
--   Jalankan di Supabase SQL Editor sebagai role postgres / service_role.
--   Zero perubahan data.
-- ============================================================================

BEGIN;

CREATE TEMP TABLE _probe_readonly_b4_b8 (
  seq SERIAL,
  bagian TEXT NOT NULL,
  skenario TEXT NOT NULL,
  hasil TEXT NOT NULL CHECK (hasil IN ('PASS', 'FAIL', 'INFO')),
  detail TEXT NOT NULL
) ON COMMIT DROP;

DO $ro$
DECLARE
  v_google_total INTEGER := 0;
  v_google_null_email INTEGER := 0;
  v_google_missing_sub INTEGER := 0;
  v_google_id_diff_sub INTEGER := 0;
  v_sample_shape TEXT := '<kosong>';

  v_job_id BIGINT;
  v_job_name TEXT;
  v_job_schedule TEXT;
  v_job_command TEXT;
  v_job_username TEXT;
  v_job_active BOOLEAN;
  v_last_run TEXT := '<belum ada riwayat>';
BEGIN
  -- --------------------------------------------------------------------------
  -- Bagian 1: B-4 Inspeksi akun Google di auth.identities & auth.users
  -- --------------------------------------------------------------------------
  BEGIN
    SELECT
      COUNT(*)::INTEGER,
      COUNT(*) FILTER (WHERE u.email IS NULL OR trim(u.email) = '')::INTEGER,
      COUNT(*) FILTER (WHERE NULLIF(trim(COALESCE(i.identity_data->>'sub', '')), '') IS NULL)::INTEGER,
      COUNT(*) FILTER (
        WHERE NULLIF(trim(COALESCE(i.identity_data->>'sub', '')), '') IS NOT NULL
          AND i.identity_data->>'sub' IS DISTINCT FROM i.id::text
      )::INTEGER
    INTO
      v_google_total,
      v_google_null_email,
      v_google_missing_sub,
      v_google_id_diff_sub
    FROM auth.identities i
    JOIN auth.users u ON u.id = i.user_id
    WHERE i.provider = 'google';

    SELECT COALESCE(
      string_agg(
        format(
          'has_sub=%s, id_eq_sub=%s, has_email=%s',
          (i.identity_data ? 'sub')::text,
          ((i.identity_data->>'sub') = i.id::text)::text,
          (u.email IS NOT NULL AND trim(u.email) <> '')::text
        ),
        ' | '
      ),
      '<tidak ada akun google>'
    )
    INTO v_sample_shape
    FROM (
      SELECT i.id, i.identity_data, i.user_id
      FROM auth.identities i
      WHERE i.provider = 'google'
      ORDER BY i.created_at DESC NULLS LAST
      LIMIT 3
    ) i
    JOIN auth.users u ON u.id = i.user_id;

    INSERT INTO _probe_readonly_b4_b8 (bagian, skenario, hasil, detail)
    VALUES (
      'B-4',
      'baca-saja: jumlah akun Google ber-email NULL & bentuk identity_data.sub',
      CASE WHEN v_google_missing_sub = 0 THEN 'INFO' ELSE 'FAIL' END,
      format(
        'total_google=%s, email_null=%s, missing_sub=%s, id_diff_sub=%s, sample=[%s]',
        v_google_total,
        v_google_null_email,
        v_google_missing_sub,
        v_google_id_diff_sub,
        v_sample_shape
      )
    );
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_readonly_b4_b8 (bagian, skenario, hasil, detail)
    VALUES ('B-4', 'baca-saja: jumlah akun Google ber-email NULL & bentuk identity_data.sub', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- Bagian 2: B-8 Inspeksi cron.job & cron.job_run_details
  -- --------------------------------------------------------------------------
  BEGIN
    IF to_regclass('cron.job') IS NULL THEN
      INSERT INTO _probe_readonly_b4_b8 (bagian, skenario, hasil, detail)
      VALUES ('B-8', 'baca-saja: cron.job username & riwayat job purge', 'FAIL', 'Tabel cron.job tidak tersedia di instance ini');
    ELSE
      SELECT jobid, jobname, schedule, command, username, active
      INTO v_job_id, v_job_name, v_job_schedule, v_job_command, v_job_username, v_job_active
      FROM cron.job
      WHERE jobname = 'purge_anonymized_user_reports_job'
      LIMIT 1;

      IF NOT FOUND THEN
        INSERT INTO _probe_readonly_b4_b8 (bagian, skenario, hasil, detail)
        VALUES ('B-8', 'baca-saja: cron.job username & riwayat job purge', 'FAIL', 'Job purge_anonymized_user_reports_job tidak ditemukan di cron.job');
      ELSE
        IF to_regclass('cron.job_run_details') IS NOT NULL THEN
          SELECT COALESCE(
            string_agg(
              format('runid=%s status=%s user=%s msg=%s', d.runid, d.status, d.username, LEFT(COALESCE(d.return_message, ''), 80)),
              ' ; '
            ),
            '<belum pernah berjalan>'
          )
          INTO v_last_run
          FROM (
            SELECT runid, status, username, return_message
            FROM cron.job_run_details
            WHERE jobid = v_job_id
            ORDER BY start_time DESC
            LIMIT 3
          ) d;
        END IF;

        INSERT INTO _probe_readonly_b4_b8 (bagian, skenario, hasil, detail)
        VALUES (
          'B-8',
          'baca-saja: cron.job username & riwayat job purge',
          'INFO',
          format(
            'jobid=%s, username=%s, active=%s, schedule=%s, command=%s, recent_runs=[%s]',
            v_job_id,
            v_job_username,
            v_job_active,
            v_job_schedule,
            v_job_command,
            v_last_run
          )
        );
      END IF;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_readonly_b4_b8 (bagian, skenario, hasil, detail)
    VALUES ('B-8', 'baca-saja: cron.job username & riwayat job purge', 'FAIL', SQLERRM);
  END;
END;
$ro$;

SELECT bagian, skenario, hasil, detail
FROM _probe_readonly_b4_b8
ORDER BY seq;

ROLLBACK;
