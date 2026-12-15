-- ============================================================================
-- Probe SQL Migrasi 159: Kedaluwarsa 7 Hari Permintaan Obrolan (Siap Tempel)
-- ============================================================================
-- Jalankan langsung di SQL Editor Supabase. Seluruh perubahan di-ROLLBACK.

BEGIN;

CREATE TEMP TABLE _probe_159_results (
  skenario text,
  hasil text,
  detail text
) ON COMMIT DROP;

DO $$
DECLARE
  v_sender uuid;
  v_receiver uuid;
  v_old_id uuid := gen_random_uuid();
  v_fresh_id uuid := gen_random_uuid();
  v_expired_count integer;
  v_old_status text;
  v_fresh_status text;
BEGIN
  SELECT id INTO v_sender FROM auth.users ORDER BY created_at ASC LIMIT 1;
  SELECT id INTO v_receiver FROM auth.users WHERE id <> v_sender ORDER BY created_at ASC LIMIT 1;

  IF v_sender IS NULL OR v_receiver IS NULL THEN
    INSERT INTO _probe_159_results VALUES ('prereq_users', 'SKIP', 'Kurang dari 2 user di auth.users');
    RETURN;
  END IF;

  INSERT INTO public.chat_requests (id, sender_id, receiver_id, invitation_note, status, created_at, updated_at)
  VALUES
    (v_old_id, v_sender, v_receiver, 'Probe permintaan lama >7 hari', 'pending', NOW() - INTERVAL '7 days 1 minute', NOW() - INTERVAL '7 days 1 minute'),
    (v_fresh_id, v_sender, v_receiver, 'Probe permintaan baru <7 hari', 'pending', NOW() - INTERVAL '6 days 23 hours', NOW() - INTERVAL '6 days 23 hours');

  SELECT public.expire_stale_chat_requests() INTO v_expired_count;

  SELECT status INTO v_old_status FROM public.chat_requests WHERE id = v_old_id;
  SELECT status INTO v_fresh_status FROM public.chat_requests WHERE id = v_fresh_id;

  IF v_old_status = 'expired' THEN
    INSERT INTO _probe_159_results VALUES ('expire_gt_7_days', 'PASS', format('status=%s (updated=%s)', v_old_status, v_expired_count));
  ELSE
    INSERT INTO _probe_159_results VALUES ('expire_gt_7_days', 'FAIL', format('expected expired, got %s', v_old_status));
  END IF;

  IF v_fresh_status = 'pending' THEN
    INSERT INTO _probe_159_results VALUES ('keep_lt_7_days', 'PASS', format('status=%s', v_fresh_status));
  ELSE
    INSERT INTO _probe_159_results VALUES ('keep_lt_7_days', 'FAIL', format('expected pending, got %s', v_fresh_status));
  END IF;
END $$;

SELECT skenario, hasil, detail FROM _probe_159_results;

ROLLBACK;
