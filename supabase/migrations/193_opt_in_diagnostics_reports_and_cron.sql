-- ==============================================================================
-- Migration: 193_opt_in_diagnostics_reports_and_cron.sql
--
-- Log Diagnostik Opt-In Panggilan + Chat (Metadata Saja).
-- Prinsip privasi ketat:
--   - Tanpa kolom identitas (user_id, room_id, message_id, username).
--   - Tanpa kolom timestamp presisi (created_at) — hanya report_day DATE.
--   - Primary key UUID acak (gen_random_uuid()), bukan BIGSERIAL berurutan.
--   - Allowlist eksplisit di kedua RPC (field liar langsung ditolak 22023).
--   - Rate limit harian bersama tanpa menyimpan user_id mentah (md5 salted harian).
--   - Retensi 30 hari via pg_cron harian (purge_expired_diagnostic_reports_job).
--   - Hanya 2 kategori: panggilan & chat (tanpa kategori ke-3).
-- ==============================================================================

BEGIN;

-- 1. Tabel laporan panggilan (1 baris per panggilan, tanpa identitas & tanpa created_at)
CREATE TABLE IF NOT EXISTS public.call_diagnostics_reports (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  report_day DATE NOT NULL DEFAULT CURRENT_DATE,
  app_version TEXT NOT NULL CHECK (app_version ~ '^[0-9]+\.[0-9]+\.[0-9]+([+-][0-9A-Za-z.-]+)?$' AND length(app_version) <= 32),
  platform TEXT NOT NULL CHECK (platform IN ('android', 'ios', 'other')),
  os_bucket TEXT NOT NULL CHECK (os_bucket IN ('lte_11', '12_13', '14_plus', 'ios_lte_16', 'ios_17_plus', 'unknown')),
  ram_bucket TEXT NOT NULL CHECK (ram_bucket IN ('lte_4gb', '6_8gb', 'gte_12gb', 'unknown')),
  cpu_cores_bucket TEXT NOT NULL CHECK (cpu_cores_bucket IN ('lte_4', '6_8', 'gt_8', 'unknown')),
  network_class TEXT NOT NULL CHECK (network_class IN ('wifi', 'cellular', 'other', 'unknown')),
  call_kind TEXT NOT NULL CHECK (call_kind IN ('voice', 'video')),
  connected BOOLEAN NOT NULL,
  failure_stage TEXT NOT NULL DEFAULT 'none' CHECK (failure_stage IN ('none', 'permission', 'turn_fetch', 'signaling', 'ice', 'peer_timeout', 'other')),
  duration_bucket TEXT NOT NULL DEFAULT 'none' CHECK (duration_bucket IN ('none', 'lt_15s', '15_60s', '1_5m', '5_15m', 'gt_15m')),
  video_codec TEXT NOT NULL DEFAULT 'none' CHECK (video_codec IN ('none', 'vp8', 'vp9', 'h264', 'av1', 'other')),
  audio_codec TEXT NOT NULL DEFAULT 'none' CHECK (audio_codec IN ('none', 'opus', 'other')),
  selected_candidate_type TEXT NOT NULL DEFAULT 'unknown' CHECK (selected_candidate_type IN ('host', 'srflx', 'prflx', 'relay', 'unknown')),
  selected_protocol TEXT NOT NULL DEFAULT 'unknown' CHECK (selected_protocol IN ('udp', 'tcp', 'tls', 'unknown')),
  turn_fetch_result TEXT NOT NULL DEFAULT 'not_used' CHECK (turn_fetch_result IN ('not_used', 'ok_cache', 'ok_network', 'fallback', 'failed')),
  end_ladder_level INT NOT NULL DEFAULT 0 CHECK (end_ladder_level BETWEEN 0 AND 10),
  ladder_transitions INT NOT NULL DEFAULT 0 CHECK (ladder_transitions BETWEEN 0 AND 1000),
  ice_restart_count INT NOT NULL DEFAULT 0 CHECK (ice_restart_count BETWEEN 0 AND 50),
  data_saver_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  receiver_quality_requests INT NOT NULL DEFAULT 0 CHECK (receiver_quality_requests BETWEEN 0 AND 200),
  freeze_count INT NOT NULL DEFAULT 0 CHECK (freeze_count BETWEEN 0 AND 1000),
  avg_rtt_ms INT NOT NULL DEFAULT 0 CHECK (avg_rtt_ms BETWEEN 0 AND 60000),
  loss_pct_x10 INT NOT NULL DEFAULT 0 CHECK (loss_pct_x10 BETWEEN 0 AND 1000),
  avg_jitter_ms INT NOT NULL DEFAULT 0 CHECK (avg_jitter_ms BETWEEN 0 AND 10000),
  quality_limitation_reason TEXT NOT NULL DEFAULT 'none' CHECK (quality_limitation_reason IN ('none', 'bandwidth', 'cpu', 'other'))
);

CREATE INDEX IF NOT EXISTS idx_call_diag_report_day ON public.call_diagnostics_reports (report_day);

-- 2. Tabel laporan chat agregat per jendela sesi (bukan per pesan)
CREATE TABLE IF NOT EXISTS public.chat_diagnostics_reports (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  report_day DATE NOT NULL DEFAULT CURRENT_DATE,
  app_version TEXT NOT NULL CHECK (app_version ~ '^[0-9]+\.[0-9]+\.[0-9]+([+-][0-9A-Za-z.-]+)?$' AND length(app_version) <= 32),
  platform TEXT NOT NULL CHECK (platform IN ('android', 'ios', 'other')),
  os_bucket TEXT NOT NULL CHECK (os_bucket IN ('lte_11', '12_13', '14_plus', 'ios_lte_16', 'ios_17_plus', 'unknown')),
  ram_bucket TEXT NOT NULL CHECK (ram_bucket IN ('lte_4gb', '6_8gb', 'gte_12gb', 'unknown')),
  cpu_cores_bucket TEXT NOT NULL CHECK (cpu_cores_bucket IN ('lte_4', '6_8', 'gt_8', 'unknown')),
  primary_network_class TEXT NOT NULL CHECK (primary_network_class IN ('wifi', 'cellular', 'other', 'unknown')),
  scope TEXT NOT NULL CHECK (scope IN ('private', 'group', 'mixed')),
  encryption_version INT NOT NULL DEFAULT 0 CHECK (encryption_version IN (0, 1, 2, 9)),
  send_attempts INT NOT NULL DEFAULT 0 CHECK (send_attempts BETWEEN 0 AND 5000),
  send_ok INT NOT NULL DEFAULT 0 CHECK (send_ok BETWEEN 0 AND 5000),
  send_fail_encrypt INT NOT NULL DEFAULT 0 CHECK (send_fail_encrypt BETWEEN 0 AND 5000),
  send_fail_upload INT NOT NULL DEFAULT 0 CHECK (send_fail_upload BETWEEN 0 AND 5000),
  send_fail_insert INT NOT NULL DEFAULT 0 CHECK (send_fail_insert BETWEEN 0 AND 5000),
  send_fail_network INT NOT NULL DEFAULT 0 CHECK (send_fail_network BETWEEN 0 AND 5000),
  send_fail_auth INT NOT NULL DEFAULT 0 CHECK (send_fail_auth BETWEEN 0 AND 5000),
  send_fail_permission INT NOT NULL DEFAULT 0 CHECK (send_fail_permission BETWEEN 0 AND 5000),
  send_fail_unknown INT NOT NULL DEFAULT 0 CHECK (send_fail_unknown BETWEEN 0 AND 5000),
  send_type_text INT NOT NULL DEFAULT 0 CHECK (send_type_text BETWEEN 0 AND 5000),
  send_type_image INT NOT NULL DEFAULT 0 CHECK (send_type_image BETWEEN 0 AND 5000),
  send_type_voice INT NOT NULL DEFAULT 0 CHECK (send_type_voice BETWEEN 0 AND 5000),
  send_type_video INT NOT NULL DEFAULT 0 CHECK (send_type_video BETWEEN 0 AND 5000),
  send_type_file INT NOT NULL DEFAULT 0 CHECK (send_type_file BETWEEN 0 AND 5000),
  send_lat_lt250ms INT NOT NULL DEFAULT 0 CHECK (send_lat_lt250ms BETWEEN 0 AND 5000),
  send_lat_250_1000ms INT NOT NULL DEFAULT 0 CHECK (send_lat_250_1000ms BETWEEN 0 AND 5000),
  send_lat_1_3s INT NOT NULL DEFAULT 0 CHECK (send_lat_1_3s BETWEEN 0 AND 5000),
  send_lat_gt3s INT NOT NULL DEFAULT 0 CHECK (send_lat_gt3s BETWEEN 0 AND 5000),
  decrypt_attempts INT NOT NULL DEFAULT 0 CHECK (decrypt_attempts BETWEEN 0 AND 10000),
  decrypt_ok INT NOT NULL DEFAULT 0 CHECK (decrypt_ok BETWEEN 0 AND 10000),
  decrypt_fail_transient INT NOT NULL DEFAULT 0 CHECK (decrypt_fail_transient BETWEEN 0 AND 10000),
  decrypt_fail_permanent INT NOT NULL DEFAULT 0 CHECK (decrypt_fail_permanent BETWEEN 0 AND 10000),
  inbox_loads INT NOT NULL DEFAULT 0 CHECK (inbox_loads BETWEEN 0 AND 1000),
  inbox_fail INT NOT NULL DEFAULT 0 CHECK (inbox_fail BETWEEN 0 AND 1000),
  inbox_tot_lt250ms INT NOT NULL DEFAULT 0 CHECK (inbox_tot_lt250ms BETWEEN 0 AND 1000),
  inbox_tot_250_1000ms INT NOT NULL DEFAULT 0 CHECK (inbox_tot_250_1000ms BETWEEN 0 AND 1000),
  inbox_tot_1_3s INT NOT NULL DEFAULT 0 CHECK (inbox_tot_1_3s BETWEEN 0 AND 1000),
  inbox_tot_gt3s INT NOT NULL DEFAULT 0 CHECK (inbox_tot_gt3s BETWEEN 0 AND 1000),
  inbox_room_bucket TEXT NOT NULL DEFAULT 'unknown' CHECK (inbox_room_bucket IN ('0', '1_5', '6_20', 'gt_20', 'unknown')),
  inbox_decrypt_jobs_bucket TEXT NOT NULL DEFAULT 'excluded' CHECK (inbox_decrypt_jobs_bucket IN ('0', '1_5', '6_20', 'gt_20', 'excluded')),
  rt_app_error INT NOT NULL DEFAULT 0 CHECK (rt_app_error BETWEEN 0 AND 500),
  rt_app_timeout INT NOT NULL DEFAULT 0 CHECK (rt_app_timeout BETWEEN 0 AND 500),
  rt_app_closed INT NOT NULL DEFAULT 0 CHECK (rt_app_closed BETWEEN 0 AND 500),
  rt_app_reconnect INT NOT NULL DEFAULT 0 CHECK (rt_app_reconnect BETWEEN 0 AND 500),
  rt_room_error INT NOT NULL DEFAULT 0 CHECK (rt_room_error BETWEEN 0 AND 500),
  rt_room_timeout INT NOT NULL DEFAULT 0 CHECK (rt_room_timeout BETWEEN 0 AND 500),
  rt_room_closed INT NOT NULL DEFAULT 0 CHECK (rt_room_closed BETWEEN 0 AND 500),
  rt_room_reconnect INT NOT NULL DEFAULT 0 CHECK (rt_room_reconnect BETWEEN 0 AND 500),
  media_up_ok INT NOT NULL DEFAULT 0 CHECK (media_up_ok BETWEEN 0 AND 1000),
  media_up_fail INT NOT NULL DEFAULT 0 CHECK (media_up_fail BETWEEN 0 AND 1000),
  media_down_ok INT NOT NULL DEFAULT 0 CHECK (media_down_ok BETWEEN 0 AND 1000),
  media_down_fail INT NOT NULL DEFAULT 0 CHECK (media_down_fail BETWEEN 0 AND 1000),
  media_size_lt1mb INT NOT NULL DEFAULT 0 CHECK (media_size_lt1mb BETWEEN 0 AND 1000),
  media_size_1_5mb INT NOT NULL DEFAULT 0 CHECK (media_size_1_5mb BETWEEN 0 AND 1000),
  media_size_5_20mb INT NOT NULL DEFAULT 0 CHECK (media_size_5_20mb BETWEEN 0 AND 1000),
  media_size_gt20mb INT NOT NULL DEFAULT 0 CHECK (media_size_gt20mb BETWEEN 0 AND 1000),
  media_dur_lt1s INT NOT NULL DEFAULT 0 CHECK (media_dur_lt1s BETWEEN 0 AND 1000),
  media_dur_1_5s INT NOT NULL DEFAULT 0 CHECK (media_dur_1_5s BETWEEN 0 AND 1000),
  media_dur_5_15s INT NOT NULL DEFAULT 0 CHECK (media_dur_5_15s BETWEEN 0 AND 1000),
  media_dur_gt15s INT NOT NULL DEFAULT 0 CHECK (media_dur_gt15s BETWEEN 0 AND 1000)
);

CREATE INDEX IF NOT EXISTS idx_chat_diag_report_day ON public.chat_diagnostics_reports (report_day);

-- 3. Tabel rate-limit harian bersama (hash harian, tanpa user_id mentah & tanpa timestamp presisi)
CREATE TABLE IF NOT EXISTS public.diagnostic_rate_limits (
  actor_hash TEXT NOT NULL,
  window_day DATE NOT NULL DEFAULT CURRENT_DATE,
  submit_count INT NOT NULL DEFAULT 1 CHECK (submit_count >= 0),
  PRIMARY KEY (actor_hash, window_day)
);

-- RLS ketat: nol policy untuk authenticated/anon
ALTER TABLE public.call_diagnostics_reports ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.chat_diagnostics_reports ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.diagnostic_rate_limits ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.call_diagnostics_reports FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.chat_diagnostics_reports FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.diagnostic_rate_limits FROM PUBLIC, anon, authenticated;

-- 4. RPC submit_call_diagnostic (allowlist ketat)
CREATE OR REPLACE FUNCTION public.submit_call_diagnostic(p_payload JSONB)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
  v_actor_hash TEXT;
  v_count INT;
  v_bad_key TEXT;
  v_report_id UUID;
  v_allowed CONSTANT TEXT[] := ARRAY[
    'app_version', 'platform', 'os_bucket', 'ram_bucket', 'cpu_cores_bucket',
    'network_class', 'call_kind', 'connected', 'failure_stage', 'duration_bucket',
    'video_codec', 'audio_codec', 'selected_candidate_type', 'selected_protocol',
    'turn_fetch_result', 'end_ladder_level', 'ladder_transitions', 'ice_restart_count',
    'data_saver_enabled', 'receiver_quality_requests', 'freeze_count',
    'avg_rtt_ms', 'loss_pct_x10', 'avg_jitter_ms', 'quality_limitation_reason'
  ];
BEGIN
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

  IF p_payload IS NULL OR jsonb_typeof(p_payload) <> 'object' THEN
    RAISE EXCEPTION 'Payload diagnostik panggilan harus berupa objek JSON.'
      USING ERRCODE = '22023';
  END IF;

  SELECT k INTO v_bad_key
  FROM jsonb_object_keys(p_payload) AS k
  WHERE NOT (k = ANY(v_allowed))
  LIMIT 1;

  IF v_bad_key IS NOT NULL THEN
    RAISE EXCEPTION 'Field diagnostik tidak diizinkan: %', v_bad_key
      USING ERRCODE = '22023';
  END IF;

  v_actor_hash := md5(v_caller_id::TEXT || '|' || CURRENT_DATE::TEXT || '|mekaar_diag_rl_v1');

  INSERT INTO public.diagnostic_rate_limits (actor_hash, window_day, submit_count)
  VALUES (v_actor_hash, CURRENT_DATE, 1)
  ON CONFLICT (actor_hash, window_day) DO UPDATE
    SET submit_count = public.diagnostic_rate_limits.submit_count + 1
  RETURNING submit_count INTO v_count;

  IF v_count > 60 THEN
    RAISE EXCEPTION 'DIAGNOSTIC_RATE_LIMITED: Batas harian laporan diagnostik tercapai.'
      USING ERRCODE = '42501';
  END IF;

  INSERT INTO public.call_diagnostics_reports (
    report_day, app_version, platform, os_bucket, ram_bucket, cpu_cores_bucket,
    network_class, call_kind, connected, failure_stage, duration_bucket,
    video_codec, audio_codec, selected_candidate_type, selected_protocol,
    turn_fetch_result, end_ladder_level, ladder_transitions, ice_restart_count,
    data_saver_enabled, receiver_quality_requests, freeze_count,
    avg_rtt_ms, loss_pct_x10, avg_jitter_ms, quality_limitation_reason
  )
  VALUES (
    CURRENT_DATE,
    p_payload->>'app_version',
    p_payload->>'platform',
    COALESCE(p_payload->>'os_bucket', 'unknown'),
    COALESCE(p_payload->>'ram_bucket', 'unknown'),
    COALESCE(p_payload->>'cpu_cores_bucket', 'unknown'),
    COALESCE(p_payload->>'network_class', 'unknown'),
    p_payload->>'call_kind',
    (p_payload->>'connected')::BOOLEAN,
    COALESCE(p_payload->>'failure_stage', 'none'),
    COALESCE(p_payload->>'duration_bucket', 'none'),
    COALESCE(p_payload->>'video_codec', 'none'),
    COALESCE(p_payload->>'audio_codec', 'none'),
    COALESCE(p_payload->>'selected_candidate_type', 'unknown'),
    COALESCE(p_payload->>'selected_protocol', 'unknown'),
    COALESCE(p_payload->>'turn_fetch_result', 'not_used'),
    COALESCE((p_payload->>'end_ladder_level')::INT, 0),
    COALESCE((p_payload->>'ladder_transitions')::INT, 0),
    COALESCE((p_payload->>'ice_restart_count')::INT, 0),
    COALESCE((p_payload->>'data_saver_enabled')::BOOLEAN, FALSE),
    COALESCE((p_payload->>'receiver_quality_requests')::INT, 0),
    COALESCE((p_payload->>'freeze_count')::INT, 0),
    COALESCE((p_payload->>'avg_rtt_ms')::INT, 0),
    COALESCE((p_payload->>'loss_pct_x10')::INT, 0),
    COALESCE((p_payload->>'avg_jitter_ms')::INT, 0),
    COALESCE(p_payload->>'quality_limitation_reason', 'none')
  )
  RETURNING id INTO v_report_id;

  RETURN v_report_id;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_call_diagnostic(JSONB) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_call_diagnostic(JSONB) TO authenticated;

-- 5. RPC submit_chat_diagnostic (allowlist ketat)
CREATE OR REPLACE FUNCTION public.submit_chat_diagnostic(p_payload JSONB)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
  v_actor_hash TEXT;
  v_count INT;
  v_bad_key TEXT;
  v_report_id UUID;
  v_total_activity INT;
  v_allowed CONSTANT TEXT[] := ARRAY[
    'app_version', 'platform', 'os_bucket', 'ram_bucket', 'cpu_cores_bucket',
    'primary_network_class', 'scope', 'encryption_version',
    'send_attempts', 'send_ok', 'send_fail_encrypt', 'send_fail_upload',
    'send_fail_insert', 'send_fail_network', 'send_fail_auth',
    'send_fail_permission', 'send_fail_unknown',
    'send_type_text', 'send_type_image', 'send_type_voice',
    'send_type_video', 'send_type_file',
    'send_lat_lt250ms', 'send_lat_250_1000ms', 'send_lat_1_3s', 'send_lat_gt3s',
    'decrypt_attempts', 'decrypt_ok', 'decrypt_fail_transient', 'decrypt_fail_permanent',
    'inbox_loads', 'inbox_fail', 'inbox_tot_lt250ms', 'inbox_tot_250_1000ms',
    'inbox_tot_1_3s', 'inbox_tot_gt3s', 'inbox_room_bucket', 'inbox_decrypt_jobs_bucket',
    'rt_app_error', 'rt_app_timeout', 'rt_app_closed', 'rt_app_reconnect',
    'rt_room_error', 'rt_room_timeout', 'rt_room_closed', 'rt_room_reconnect',
    'media_up_ok', 'media_up_fail', 'media_down_ok', 'media_down_fail',
    'media_size_lt1mb', 'media_size_1_5mb', 'media_size_5_20mb', 'media_size_gt20mb',
    'media_dur_lt1s', 'media_dur_1_5s', 'media_dur_5_15s', 'media_dur_gt15s'
  ];
BEGIN
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

  IF p_payload IS NULL OR jsonb_typeof(p_payload) <> 'object' THEN
    RAISE EXCEPTION 'Payload diagnostik chat harus berupa objek JSON.'
      USING ERRCODE = '22023';
  END IF;

  SELECT k INTO v_bad_key
  FROM jsonb_object_keys(p_payload) AS k
  WHERE NOT (k = ANY(v_allowed))
  LIMIT 1;

  IF v_bad_key IS NOT NULL THEN
    RAISE EXCEPTION 'Field diagnostik tidak diizinkan: %', v_bad_key
      USING ERRCODE = '22023';
  END IF;

  v_total_activity :=
    COALESCE((p_payload->>'send_attempts')::INT, 0) +
    COALESCE((p_payload->>'decrypt_attempts')::INT, 0) +
    COALESCE((p_payload->>'inbox_loads')::INT, 0) +
    COALESCE((p_payload->>'rt_app_error')::INT, 0) +
    COALESCE((p_payload->>'rt_app_timeout')::INT, 0) +
    COALESCE((p_payload->>'rt_app_closed')::INT, 0) +
    COALESCE((p_payload->>'rt_app_reconnect')::INT, 0) +
    COALESCE((p_payload->>'rt_room_error')::INT, 0) +
    COALESCE((p_payload->>'rt_room_timeout')::INT, 0) +
    COALESCE((p_payload->>'rt_room_closed')::INT, 0) +
    COALESCE((p_payload->>'rt_room_reconnect')::INT, 0) +
    COALESCE((p_payload->>'media_up_ok')::INT, 0) +
    COALESCE((p_payload->>'media_up_fail')::INT, 0) +
    COALESCE((p_payload->>'media_down_ok')::INT, 0) +
    COALESCE((p_payload->>'media_down_fail')::INT, 0);

  IF v_total_activity <= 0 THEN
    RAISE EXCEPTION 'Laporan diagnostik chat kosong tidak diterima.'
      USING ERRCODE = '22023';
  END IF;

  v_actor_hash := md5(v_caller_id::TEXT || '|' || CURRENT_DATE::TEXT || '|mekaar_diag_rl_v1');

  INSERT INTO public.diagnostic_rate_limits (actor_hash, window_day, submit_count)
  VALUES (v_actor_hash, CURRENT_DATE, 1)
  ON CONFLICT (actor_hash, window_day) DO UPDATE
    SET submit_count = public.diagnostic_rate_limits.submit_count + 1
  RETURNING submit_count INTO v_count;

  IF v_count > 60 THEN
    RAISE EXCEPTION 'DIAGNOSTIC_RATE_LIMITED: Batas harian laporan diagnostik tercapai.'
      USING ERRCODE = '42501';
  END IF;

  INSERT INTO public.chat_diagnostics_reports (
    report_day, app_version, platform, os_bucket, ram_bucket, cpu_cores_bucket,
    primary_network_class, scope, encryption_version,
    send_attempts, send_ok, send_fail_encrypt, send_fail_upload,
    send_fail_insert, send_fail_network, send_fail_auth,
    send_fail_permission, send_fail_unknown,
    send_type_text, send_type_image, send_type_voice,
    send_type_video, send_type_file,
    send_lat_lt250ms, send_lat_250_1000ms, send_lat_1_3s, send_lat_gt3s,
    decrypt_attempts, decrypt_ok, decrypt_fail_transient, decrypt_fail_permanent,
    inbox_loads, inbox_fail, inbox_tot_lt250ms, inbox_tot_250_1000ms,
    inbox_tot_1_3s, inbox_tot_gt3s, inbox_room_bucket, inbox_decrypt_jobs_bucket,
    rt_app_error, rt_app_timeout, rt_app_closed, rt_app_reconnect,
    rt_room_error, rt_room_timeout, rt_room_closed, rt_room_reconnect,
    media_up_ok, media_up_fail, media_down_ok, media_down_fail,
    media_size_lt1mb, media_size_1_5mb, media_size_5_20mb, media_size_gt20mb,
    media_dur_lt1s, media_dur_1_5s, media_dur_5_15s, media_dur_gt15s
  )
  VALUES (
    CURRENT_DATE,
    p_payload->>'app_version',
    p_payload->>'platform',
    COALESCE(p_payload->>'os_bucket', 'unknown'),
    COALESCE(p_payload->>'ram_bucket', 'unknown'),
    COALESCE(p_payload->>'cpu_cores_bucket', 'unknown'),
    COALESCE(p_payload->>'primary_network_class', 'unknown'),
    p_payload->>'scope',
    COALESCE((p_payload->>'encryption_version')::INT, 0),
    COALESCE((p_payload->>'send_attempts')::INT, 0),
    COALESCE((p_payload->>'send_ok')::INT, 0),
    COALESCE((p_payload->>'send_fail_encrypt')::INT, 0),
    COALESCE((p_payload->>'send_fail_upload')::INT, 0),
    COALESCE((p_payload->>'send_fail_insert')::INT, 0),
    COALESCE((p_payload->>'send_fail_network')::INT, 0),
    COALESCE((p_payload->>'send_fail_auth')::INT, 0),
    COALESCE((p_payload->>'send_fail_permission')::INT, 0),
    COALESCE((p_payload->>'send_fail_unknown')::INT, 0),
    COALESCE((p_payload->>'send_type_text')::INT, 0),
    COALESCE((p_payload->>'send_type_image')::INT, 0),
    COALESCE((p_payload->>'send_type_voice')::INT, 0),
    COALESCE((p_payload->>'send_type_video')::INT, 0),
    COALESCE((p_payload->>'send_type_file')::INT, 0),
    COALESCE((p_payload->>'send_lat_lt250ms')::INT, 0),
    COALESCE((p_payload->>'send_lat_250_1000ms')::INT, 0),
    COALESCE((p_payload->>'send_lat_1_3s')::INT, 0),
    COALESCE((p_payload->>'send_lat_gt3s')::INT, 0),
    COALESCE((p_payload->>'decrypt_attempts')::INT, 0),
    COALESCE((p_payload->>'decrypt_ok')::INT, 0),
    COALESCE((p_payload->>'decrypt_fail_transient')::INT, 0),
    COALESCE((p_payload->>'decrypt_fail_permanent')::INT, 0),
    COALESCE((p_payload->>'inbox_loads')::INT, 0),
    COALESCE((p_payload->>'inbox_fail')::INT, 0),
    COALESCE((p_payload->>'inbox_tot_lt250ms')::INT, 0),
    COALESCE((p_payload->>'inbox_tot_250_1000ms')::INT, 0),
    COALESCE((p_payload->>'inbox_tot_1_3s')::INT, 0),
    COALESCE((p_payload->>'inbox_tot_gt3s')::INT, 0),
    COALESCE(p_payload->>'inbox_room_bucket', 'unknown'),
    COALESCE(p_payload->>'inbox_decrypt_jobs_bucket', 'excluded'),
    COALESCE((p_payload->>'rt_app_error')::INT, 0),
    COALESCE((p_payload->>'rt_app_timeout')::INT, 0),
    COALESCE((p_payload->>'rt_app_closed')::INT, 0),
    COALESCE((p_payload->>'rt_app_reconnect')::INT, 0),
    COALESCE((p_payload->>'rt_room_error')::INT, 0),
    COALESCE((p_payload->>'rt_room_timeout')::INT, 0),
    COALESCE((p_payload->>'rt_room_closed')::INT, 0),
    COALESCE((p_payload->>'rt_room_reconnect')::INT, 0),
    COALESCE((p_payload->>'media_up_ok')::INT, 0),
    COALESCE((p_payload->>'media_up_fail')::INT, 0),
    COALESCE((p_payload->>'media_down_ok')::INT, 0),
    COALESCE((p_payload->>'media_down_fail')::INT, 0),
    COALESCE((p_payload->>'media_size_lt1mb')::INT, 0),
    COALESCE((p_payload->>'media_size_1_5mb')::INT, 0),
    COALESCE((p_payload->>'media_size_5_20mb')::INT, 0),
    COALESCE((p_payload->>'media_size_gt20mb')::INT, 0),
    COALESCE((p_payload->>'media_dur_lt1s')::INT, 0),
    COALESCE((p_payload->>'media_dur_1_5s')::INT, 0),
    COALESCE((p_payload->>'media_dur_5_15s')::INT, 0),
    COALESCE((p_payload->>'media_dur_gt15s')::INT, 0)
  )
  RETURNING id INTO v_report_id;

  RETURN v_report_id;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_chat_diagnostic(JSONB) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_chat_diagnostic(JSONB) TO authenticated;

-- 6. Retensi 30 hari + bersihkan rate-limit hari sebelumnya
CREATE OR REPLACE FUNCTION public.purge_expired_diagnostic_reports(
  p_retention_days INT DEFAULT 30
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_call_del INT := 0;
  v_chat_del INT := 0;
  v_rl_del INT := 0;
BEGIN
  DELETE FROM public.call_diagnostics_reports
  WHERE report_day < (CURRENT_DATE - GREATEST(p_retention_days, 1));
  GET DIAGNOSTICS v_call_del = ROW_COUNT;

  DELETE FROM public.chat_diagnostics_reports
  WHERE report_day < (CURRENT_DATE - GREATEST(p_retention_days, 1));
  GET DIAGNOSTICS v_chat_del = ROW_COUNT;

  DELETE FROM public.diagnostic_rate_limits
  WHERE window_day < CURRENT_DATE;
  GET DIAGNOSTICS v_rl_del = ROW_COUNT;

  RETURN jsonb_build_object(
    'call_deleted', v_call_del,
    'chat_deleted', v_chat_del,
    'rate_limit_deleted', v_rl_del
  );
END;
$$;

REVOKE ALL ON FUNCTION public.purge_expired_diagnostic_reports(INT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.purge_expired_diagnostic_reports(INT) TO service_role;

-- 7. Jadwal pg_cron harian (pola migrasi 160/187)
DO $cron_assert$
DECLARE
  v_job RECORD;
  v_expected_schedule CONSTANT TEXT := '37 3 * * *';
  v_expected_command  CONSTANT TEXT := 'SELECT public.purge_expired_diagnostic_reports(30);';
BEGIN
  IF EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pg_cron') THEN
    CREATE EXTENSION IF NOT EXISTS pg_cron;
  END IF;

  IF to_regclass('cron.job') IS NULL THEN
    RAISE NOTICE 'cron.job tidak tersedia; lewati penjadwalan purge_expired_diagnostic_reports_job.';
    RETURN;
  END IF;

  SELECT jobid, jobname, schedule, command, active, username
  INTO v_job
  FROM cron.job
  WHERE jobname = 'purge_expired_diagnostic_reports_job'
  LIMIT 1;

  IF NOT FOUND THEN
    IF to_regprocedure('cron.schedule(text,text,text)') IS NOT NULL THEN
      PERFORM cron.schedule(
        'purge_expired_diagnostic_reports_job',
        v_expected_schedule,
        v_expected_command
      );
    END IF;
  ELSIF v_job.active IS DISTINCT FROM TRUE
        OR v_job.schedule IS DISTINCT FROM v_expected_schedule
        OR v_job.command IS DISTINCT FROM v_expected_command THEN
    UPDATE cron.job
    SET schedule = v_expected_schedule,
        command = v_expected_command,
        active = TRUE
    WHERE jobid = v_job.jobid;
  END IF;
END
$cron_assert$;

-- 8. View agregat harian khusus operator (service_role)
CREATE OR REPLACE VIEW public.v_daily_call_diagnostics AS
SELECT
  report_day,
  call_kind,
  video_codec,
  selected_candidate_type,
  network_class,
  COUNT(*) AS total_calls,
  COUNT(*) FILTER (WHERE connected) AS connected_calls,
  ROUND(AVG(freeze_count)::NUMERIC, 2) AS avg_freezes,
  ROUND(AVG(avg_rtt_ms)::NUMERIC, 2) AS avg_rtt_ms,
  ROUND(AVG(loss_pct_x10)::NUMERIC / 10.0, 2) AS avg_loss_pct,
  ROUND(AVG(end_ladder_level)::NUMERIC, 2) AS avg_end_ladder_level,
  SUM(ice_restart_count) AS total_ice_restarts
FROM public.call_diagnostics_reports
GROUP BY report_day, call_kind, video_codec, selected_candidate_type, network_class;

CREATE OR REPLACE VIEW public.v_daily_chat_diagnostics AS
SELECT
  report_day,
  scope,
  encryption_version,
  COUNT(*) AS windows,
  SUM(send_attempts) AS send_attempts,
  SUM(send_ok) AS send_ok,
  SUM(send_fail_encrypt) AS send_fail_encrypt,
  SUM(send_fail_upload) AS send_fail_upload,
  SUM(send_fail_insert) AS send_fail_insert,
  SUM(send_fail_network) AS send_fail_network,
  SUM(send_fail_auth) AS send_fail_auth,
  SUM(send_fail_permission) AS send_fail_permission,
  SUM(send_fail_unknown) AS send_fail_unknown,
  SUM(decrypt_attempts) AS decrypt_attempts,
  SUM(decrypt_ok) AS decrypt_ok,
  SUM(decrypt_fail_transient) AS decrypt_fail_transient,
  SUM(decrypt_fail_permanent) AS decrypt_fail_permanent,
  SUM(inbox_loads) AS inbox_loads,
  SUM(inbox_fail) AS inbox_fail,
  SUM(rt_app_error + rt_room_error) AS rt_errors,
  SUM(rt_app_timeout + rt_room_timeout) AS rt_timeouts,
  SUM(rt_app_reconnect + rt_room_reconnect) AS rt_reconnects,
  SUM(media_up_ok) AS media_up_ok,
  SUM(media_up_fail) AS media_up_fail,
  SUM(media_down_ok) AS media_down_ok,
  SUM(media_down_fail) AS media_down_fail
FROM public.chat_diagnostics_reports
GROUP BY report_day, scope, encryption_version;

REVOKE ALL ON public.v_daily_call_diagnostics FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.v_daily_call_diagnostics TO service_role;

REVOKE ALL ON public.v_daily_chat_diagnostics FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.v_daily_chat_diagnostics TO service_role;

COMMIT;
