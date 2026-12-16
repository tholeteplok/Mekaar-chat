-- ============================================================================
-- Probe SQL Migrasi 159 & 160: Kedaluwarsa 7 Hari + pg_cron + REVOKE (Siap Tempel)
-- ============================================================================
-- PRASYARAT:
--   - Migrasi 159 (`159_chat_requests_7day_expiry.sql`) dan
--     Migrasi 160 (`160_schedule_expire_stale_chat_requests.sql`) sudah
--     diterapkan (live) pada database Supabase target.
--
-- CARA PAKAI:
--   - Tempel seluruh isi berkas ini ke SQL Editor Supabase lalu jalankan.
--   - Seluruh mutasi data uji dibungkus BEGIN ... ROLLBACK sehingga aman
--     dijalankan pada database live tanpa meninggalkan baris uji.
--
-- HASIL DIHARAPKAN:
--   - Seluruh 7 baris skenario berstatus `PASS`:
--       1. expire_gt_7_days          -> PASS (status='expired')
--       2. expire_exact_7_days       -> PASS (status='expired')
--       3. keep_lt_7_days            -> PASS (status='pending')
--       4. pg_cron_job_config        -> PASS (active=true, schedule='17 * * * *',
--                                             command='SELECT public.expire_stale_chat_requests();',
--                                             username IN ('postgres','supabase_admin'))
--       5. priv_anon_denied          -> PASS
--       6. priv_authenticated_denied -> PASS
--       7. priv_service_role_granted -> PASS
-- ============================================================================

BEGIN;

CREATE TEMP TABLE _probe_159_160_results (
  skenario text,
  hasil text,
  detail text
) ON COMMIT DROP;

DO $$
DECLARE
  v_sender uuid;
  v_receiver uuid;
  v_old_id uuid := gen_random_uuid();
  v_exact_id uuid := gen_random_uuid();
  v_fresh_id uuid := gen_random_uuid();
  v_expired_count integer;
  v_old_status text;
  v_exact_status text;
  v_fresh_status text;
  v_job RECORD;
  v_anon_exec boolean;
  v_auth_exec boolean;
  v_srv_exec boolean;
BEGIN
  -- 1-3. Uji fungsi expire_stale_chat_requests() (>7 hari, tepat 7 hari, <7 hari)
  SELECT id INTO v_sender FROM auth.users ORDER BY created_at ASC LIMIT 1;
  SELECT id INTO v_receiver FROM auth.users WHERE id <> v_sender ORDER BY created_at ASC LIMIT 1;

  IF v_sender IS NULL OR v_receiver IS NULL THEN
    INSERT INTO _probe_159_160_results VALUES ('expire_gt_7_days', 'FAIL', 'Kurang dari 2 user di auth.users');
    INSERT INTO _probe_159_160_results VALUES ('expire_exact_7_days', 'FAIL', 'Kurang dari 2 user di auth.users');
    INSERT INTO _probe_159_160_results VALUES ('keep_lt_7_days', 'FAIL', 'Kurang dari 2 user di auth.users');
  ELSE
    INSERT INTO public.chat_requests (id, sender_id, receiver_id, invitation_note, status, created_at, updated_at)
    VALUES
      (v_old_id, v_sender, v_receiver, 'Probe permintaan >7 hari', 'pending', NOW() - INTERVAL '7 days 1 minute', NOW() - INTERVAL '7 days 1 minute'),
      (v_exact_id, v_sender, v_receiver, 'Probe permintaan tepat 7 hari', 'pending', NOW() - INTERVAL '7 days', NOW() - INTERVAL '7 days'),
      (v_fresh_id, v_sender, v_receiver, 'Probe permintaan <7 hari', 'pending', NOW() - INTERVAL '6 days 23 hours', NOW() - INTERVAL '6 days 23 hours');

    SELECT public.expire_stale_chat_requests() INTO v_expired_count;

    SELECT status INTO v_old_status FROM public.chat_requests WHERE id = v_old_id;
    SELECT status INTO v_exact_status FROM public.chat_requests WHERE id = v_exact_id;
    SELECT status INTO v_fresh_status FROM public.chat_requests WHERE id = v_fresh_id;

    IF v_old_status = 'expired' THEN
      INSERT INTO _probe_159_160_results VALUES ('expire_gt_7_days', 'PASS', format('status=%s (updated=%s)', v_old_status, v_expired_count));
    ELSE
      INSERT INTO _probe_159_160_results VALUES ('expire_gt_7_days', 'FAIL', format('expected expired, got %s', v_old_status));
    END IF;

    IF v_exact_status = 'expired' THEN
      INSERT INTO _probe_159_160_results VALUES ('expire_exact_7_days', 'PASS', format('status=%s', v_exact_status));
    ELSE
      INSERT INTO _probe_159_160_results VALUES ('expire_exact_7_days', 'FAIL', format('expected expired, got %s', v_exact_status));
    END IF;

    IF v_fresh_status = 'pending' THEN
      INSERT INTO _probe_159_160_results VALUES ('keep_lt_7_days', 'PASS', format('status=%s', v_fresh_status));
    ELSE
      INSERT INTO _probe_159_160_results VALUES ('keep_lt_7_days', 'FAIL', format('expected pending, got %s', v_fresh_status));
    END IF;
  END IF;

  -- 4. Uji konfigurasi job pg_cron
  IF to_regclass('cron.job') IS NULL THEN
    INSERT INTO _probe_159_160_results VALUES ('pg_cron_job_config', 'FAIL', 'Tabel cron.job tidak tersedia');
  ELSE
    SELECT jobid, jobname, schedule, command, active, username
    INTO v_job
    FROM cron.job
    WHERE jobname = 'expire_stale_chat_requests_job'
    LIMIT 1;

    IF NOT FOUND THEN
      INSERT INTO _probe_159_160_results VALUES ('pg_cron_job_config', 'FAIL', 'Job expire_stale_chat_requests_job tidak ditemukan');
    ELSIF v_job.active IS TRUE
          AND v_job.schedule = '17 * * * *'
          AND v_job.command = 'SELECT public.expire_stale_chat_requests();'
          AND COALESCE(v_job.username, '') IN ('postgres', 'supabase_admin') THEN
      INSERT INTO _probe_159_160_results VALUES (
        'pg_cron_job_config',
        'PASS',
        format('active=%s schedule=%s username=%s', v_job.active, v_job.schedule, v_job.username)
      );
    ELSE
      INSERT INTO _probe_159_160_results VALUES (
        'pg_cron_job_config',
        'FAIL',
        format('active=%s schedule=%s command=%s username=%s', v_job.active, v_job.schedule, v_job.command, v_job.username)
      );
    END IF;
  END IF;

  -- 5-7. Uji privilege EXECUTE per role (anon, authenticated, service_role)
  v_anon_exec := has_function_privilege('anon', 'public.expire_stale_chat_requests()', 'EXECUTE');
  v_auth_exec := has_function_privilege('authenticated', 'public.expire_stale_chat_requests()', 'EXECUTE');
  v_srv_exec  := has_function_privilege('service_role', 'public.expire_stale_chat_requests()', 'EXECUTE');

  IF NOT v_anon_exec THEN
    INSERT INTO _probe_159_160_results VALUES ('priv_anon_denied', 'PASS', 'anon tidak punya EXECUTE');
  ELSE
    INSERT INTO _probe_159_160_results VALUES ('priv_anon_denied', 'FAIL', 'anon masih punya EXECUTE');
  END IF;

  IF NOT v_auth_exec THEN
    INSERT INTO _probe_159_160_results VALUES ('priv_authenticated_denied', 'PASS', 'authenticated tidak punya EXECUTE');
  ELSE
    INSERT INTO _probe_159_160_results VALUES ('priv_authenticated_denied', 'FAIL', 'authenticated masih punya EXECUTE');
  END IF;

  IF v_srv_exec THEN
    INSERT INTO _probe_159_160_results VALUES ('priv_service_role_granted', 'PASS', 'service_role punya EXECUTE');
  ELSE
    INSERT INTO _probe_159_160_results VALUES ('priv_service_role_granted', 'FAIL', 'service_role tidak punya EXECUTE');
  END IF;
END $$;

SELECT skenario, hasil, detail FROM _probe_159_160_results;

ROLLBACK;
