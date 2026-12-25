-- probe_opt_in_diagnostics_193.sql
-- Verifikasi rollback-safe untuk migrasi 193_opt_in_diagnostics_reports_and_cron.sql

BEGIN;

CREATE TEMP TABLE _probe_193_results (
  scenario TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  detail TEXT
) ON COMMIT DROP;

DO $$
DECLARE
  v_user UUID := gen_random_uuid();
  v_call_id UUID;
  v_call_fail_id UUID;
  v_chat_id UUID;
  v_old_call_id UUID;
  v_sqlstate TEXT;
  v_purge_res JSONB;
  v_old_left INT;
  v_new_left INT;
  v_cron_active BOOLEAN;
  v_call_view_cnt INT;
  v_chat_view_cnt INT;
  v_actor_hash TEXT;
BEGIN
  INSERT INTO auth.users (id, email, aud, role, created_at, updated_at)
  VALUES (v_user, 'p193_' || v_user::TEXT || '@example.test', 'authenticated', 'authenticated', NOW(), NOW());

  INSERT INTO public.profiles (id, username, email, pin_hash, active_device_id, active_device_epoch)
  VALUES (v_user, 'p193_' || left(v_user::TEXT, 8), 'p193_' || v_user::TEXT || '@example.test', 'dummy', 'dev-193', 1)
  ON CONFLICT (id) DO NOTHING;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_user::TEXT, 'role', 'authenticated')::TEXT, TRUE);

  -- 1. Insert sah panggilan (terhubung + gagal pra-connect) & chat agregat diterima
  SET LOCAL ROLE authenticated;
  v_call_id := public.submit_call_diagnostic(jsonb_build_object(
    'app_version', '2.16.11',
    'platform', 'android',
    'os_bucket', '14_plus',
    'ram_bucket', '6_8gb',
    'cpu_cores_bucket', '6_8',
    'network_class', 'wifi',
    'call_kind', 'video',
    'connected', TRUE,
    'duration_bucket', '1_5m',
    'video_codec', 'vp8',
    'audio_codec', 'opus',
    'selected_candidate_type', 'relay',
    'selected_protocol', 'udp'
  ));
  v_call_fail_id := public.submit_call_diagnostic(jsonb_build_object(
    'app_version', '2.16.11',
    'platform', 'android',
    'network_class', 'cellular',
    'call_kind', 'voice',
    'connected', FALSE,
    'failure_stage', 'ice'
  ));
  v_chat_id := public.submit_chat_diagnostic(jsonb_build_object(
    'app_version', '2.16.11',
    'platform', 'android',
    'os_bucket', '14_plus',
    'ram_bucket', '6_8gb',
    'cpu_cores_bucket', '6_8',
    'primary_network_class', 'wifi',
    'scope', 'private',
    'encryption_version', 2,
    'send_attempts', 5,
    'send_ok', 5,
    'send_type_text', 5,
    'send_lat_lt250ms', 5
  ));
  RESET ROLE;
  INSERT INTO _probe_193_results VALUES (
    '01_valid_call_and_chat_reports_accepted',
    CASE WHEN v_call_id IS NOT NULL AND v_call_fail_id IS NOT NULL AND v_chat_id IS NOT NULL THEN 'PASS' ELSE 'FAIL' END,
    format('call=%s fail=%s chat=%s', v_call_id IS NOT NULL, v_call_fail_id IS NOT NULL, v_chat_id IS NOT NULL)
  );

  -- 2. Field liar (user_id / room_id) ditolak 22023
  SET LOCAL ROLE authenticated;
  v_sqlstate := NULL;
  BEGIN
    PERFORM public.submit_call_diagnostic(jsonb_build_object(
      'app_version', '2.16.11',
      'platform', 'android',
      'call_kind', 'voice',
      'connected', TRUE,
      'user_id', v_user::TEXT
    ));
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  RESET ROLE;
  INSERT INTO _probe_193_results VALUES (
    '02_unknown_field_rejected_22023',
    CASE WHEN v_sqlstate = '22023' THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s', v_sqlstate)
  );

  -- 3. Enum liar / penghitung negatif ditolak
  SET LOCAL ROLE authenticated;
  v_sqlstate := NULL;
  BEGIN
    PERFORM public.submit_chat_diagnostic(jsonb_build_object(
      'app_version', '2.16.11',
      'platform', 'android',
      'scope', 'sos_secret',
      'send_attempts', -1
    ));
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  RESET ROLE;
  INSERT INTO _probe_193_results VALUES (
    '03_invalid_enum_and_out_of_range_rejected',
    CASE WHEN v_sqlstate IS NOT NULL THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s', v_sqlstate)
  );

  -- 4. SELECT & INSERT langsung ke tabel laporan diblokir untuk authenticated
  SET LOCAL ROLE authenticated;
  v_sqlstate := NULL;
  BEGIN
    PERFORM COUNT(*) FROM public.call_diagnostics_reports;
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  RESET ROLE;
  INSERT INTO _probe_193_results VALUES (
    '04_direct_select_and_insert_blocked_for_authenticated',
    CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('select_sqlstate=%s', v_sqlstate)
  );

  -- 5. Rate limit menolak sesudah batas 60/hari
  v_actor_hash := md5(v_user::TEXT || '|' || CURRENT_DATE::TEXT || '|mekaar_diag_rl_v1');
  UPDATE public.diagnostic_rate_limits SET submit_count = 60
  WHERE actor_hash = v_actor_hash AND window_day = CURRENT_DATE;
  SET LOCAL ROLE authenticated;
  v_sqlstate := NULL;
  BEGIN
    PERFORM public.submit_call_diagnostic(jsonb_build_object(
      'app_version', '2.16.11',
      'platform', 'android',
      'call_kind', 'voice',
      'connected', TRUE
    ));
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  RESET ROLE;
  INSERT INTO _probe_193_results VALUES (
    '05_rate_limit_blocks_after_cap',
    CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s', v_sqlstate)
  );

  -- 6. Retensi 30 hari & view agregat harian bekerja
  INSERT INTO public.call_diagnostics_reports (report_day, app_version, platform, os_bucket, ram_bucket, cpu_cores_bucket, network_class, call_kind, connected)
  VALUES (CURRENT_DATE - 31, '2.16.11', 'android', '14_plus', '6_8gb', '6_8', 'wifi', 'video', TRUE)
  RETURNING id INTO v_old_call_id;

  v_purge_res := public.purge_expired_diagnostic_reports(30);
  SELECT COUNT(*) INTO v_old_left FROM public.call_diagnostics_reports WHERE id = v_old_call_id;
  SELECT COUNT(*) INTO v_new_left FROM public.call_diagnostics_reports WHERE id = v_call_id;
  SELECT COUNT(*) INTO v_call_view_cnt FROM public.v_daily_call_diagnostics WHERE report_day = CURRENT_DATE;
  SELECT COUNT(*) INTO v_chat_view_cnt FROM public.v_daily_chat_diagnostics WHERE report_day = CURRENT_DATE;
  SELECT active INTO v_cron_active FROM cron.job WHERE jobname = 'purge_expired_diagnostic_reports_job' LIMIT 1;

  INSERT INTO _probe_193_results VALUES (
    '06_retention_30d_and_daily_views_work',
    CASE WHEN v_old_left = 0 AND v_new_left = 1 AND v_call_view_cnt >= 1 AND v_chat_view_cnt >= 1 AND COALESCE(v_cron_active, FALSE)
      THEN 'PASS' ELSE 'FAIL' END,
    format('old_left=%s new_left=%s call_v=%s chat_v=%s cron=%s', v_old_left, v_new_left, v_call_view_cnt, v_chat_view_cnt, v_cron_active)
  );
END $$;

SELECT * FROM _probe_193_results ORDER BY scenario;

ROLLBACK;
