-- Migration 202: Hardening Idempotensi, Heartbeat, Expiry, dan Guard Status SOS
-- Basis: feat/protocol-v2-phase5 @ 53c075b7
-- Keputusan terkunci pemilik repo:
--   §2 Expiry antrean offline 30 menit + kolom pressed_at anti-bypass.
--   §3 Heartbeat last_seen_at tanpa koordinat (idle server 30 menit, plafon 12 jam).
--   §4 Dedupe duplikat aktif lama: pertahankan paling akhir (started_at DESC, id DESC).
--   §5 Cancel pasca-dispatch memakai ended_reason = 'cancelled_after_dispatch'.
--   §6 sos_public_key late-pin sekali saja (immutable sesudah terisi; selaras migrasi 131).

BEGIN;

-- ============================================================================
-- 1. Dedupe sesi SOS aktif lama SEBELUM partial unique index
-- ============================================================================
WITH ranked AS (
  SELECT id,
         ROW_NUMBER() OVER (
           PARTITION BY user_id
           ORDER BY started_at DESC, id DESC
         ) AS rn
  FROM public.sos_sessions
  WHERE status = 'active'
)
UPDATE public.sos_sessions s
SET status = 'auto_ended',
    ended_at = COALESCE(s.ended_at, now()),
    ended_reason = COALESCE(s.ended_reason, 'deduped_migration')
FROM ranked r
WHERE s.id = r.id
  AND r.rn > 1;

-- ============================================================================
-- 2. Kolom baru: client_request_id, pressed_at, last_seen_at
-- ============================================================================
ALTER TABLE public.sos_sessions
  ADD COLUMN IF NOT EXISTS client_request_id TEXT,
  ADD COLUMN IF NOT EXISTS pressed_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS last_seen_at TIMESTAMPTZ;

UPDATE public.sos_sessions
SET last_seen_at = started_at
WHERE status = 'active'
  AND last_seen_at IS NULL;

-- ============================================================================
-- 3. Indeks unik idempotensi, indeks pendukung cron/ping, & replica identity
-- ============================================================================
CREATE UNIQUE INDEX IF NOT EXISTS uidx_sos_sessions_one_active_per_user
  ON public.sos_sessions (user_id)
  WHERE status = 'active';

CREATE UNIQUE INDEX IF NOT EXISTS uidx_sos_sessions_user_client_req
  ON public.sos_sessions (user_id, client_request_id)
  WHERE client_request_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_sos_sessions_status_started_at
  ON public.sos_sessions (status, started_at);

CREATE INDEX IF NOT EXISTS idx_location_pings_session_timestamp_desc
  ON public.location_pings (session_id, "timestamp" DESC);

ALTER TABLE public.sos_sessions REPLICA IDENTITY FULL;

-- ============================================================================
-- 4. Guard BEFORE UPDATE pada sos_sessions (tidak memblokir cron / service_role)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.guard_sos_session_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text := COALESCE(current_setting('role', true), '');
  v_uid uuid := auth.uid();
BEGIN
  -- Cron / postgres / service_role diizinkan menutup sesi secara otomatis.
  IF v_role = 'service_role' OR v_uid IS NULL THEN
    RETURN NEW;
  END IF;

  IF v_uid = OLD.user_id THEN
    IF NEW.user_id IS DISTINCT FROM OLD.user_id THEN
      RAISE EXCEPTION 'user_id sesi SOS tidak dapat diubah'
        USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.started_at IS DISTINCT FROM OLD.started_at THEN
      RAISE EXCEPTION 'started_at sesi SOS tidak dapat diubah'
        USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.pressed_at IS DISTINCT FROM OLD.pressed_at THEN
      RAISE EXCEPTION 'pressed_at sesi SOS tidak dapat diubah'
        USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.client_request_id IS DISTINCT FROM OLD.client_request_id THEN
      RAISE EXCEPTION 'client_request_id sesi SOS tidak dapat diubah'
        USING ERRCODE = 'check_violation';
    END IF;

    -- Late-pin sekali saja: boleh dari NULL -> non-NULL, dilarang ubah sesudah terisi.
    IF OLD.sos_public_key IS NOT NULL
       AND NEW.sos_public_key IS DISTINCT FROM OLD.sos_public_key THEN
      RAISE EXCEPTION 'sos_public_key tidak dapat diubah setelah sesi SOS disematkan'
        USING ERRCODE = 'check_violation';
    END IF;

    -- Transisi status hanya dari active ke terminal; dilarang reaktivasi.
    IF OLD.status <> 'active' AND NEW.status IS DISTINCT FROM OLD.status THEN
      RAISE EXCEPTION 'Status sesi SOS yang sudah berakhir tidak dapat diubah kembali'
        USING ERRCODE = 'check_violation';
    END IF;
    IF OLD.status = 'active'
       AND NEW.status NOT IN ('active', 'ended', 'cancelled', 'resolved') THEN
      RAISE EXCEPTION 'Transisi status sesi SOS tidak valid: %', NEW.status
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_sos_session_update ON public.sos_sessions;
CREATE TRIGGER trg_guard_sos_session_update
  BEFORE UPDATE ON public.sos_sessions
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_sos_session_update();

-- ============================================================================
-- 5. RPC idempoten start_sos (dipakai Dart & Kotlin — nol alert ganda)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.start_sos(
  p_gps boolean DEFAULT true,
  p_mic boolean DEFAULT false,
  p_video boolean DEFAULT false,
  p_sos_public_key text DEFAULT NULL,
  p_client_request_id text DEFAULT NULL,
  p_pressed_at timestamptz DEFAULT NULL
)
RETURNS public.sos_sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_now timestamptz := now();
  v_pressed_at timestamptz;
  v_req_id text := NULLIF(btrim(COALESCE(p_client_request_id, '')), '');
  v_pub text := NULLIF(btrim(COALESCE(p_sos_public_key, '')), '');
  v_row public.sos_sessions;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF p_pressed_at IS NOT NULL THEN
    IF p_pressed_at < v_now - interval '30 minutes' THEN
      RAISE EXCEPTION 'SOS_REQUEST_EXPIRED'
        USING ERRCODE = 'check_violation';
    END IF;
    IF p_pressed_at > v_now + interval '2 minutes' THEN
      v_pressed_at := v_now;
    ELSE
      v_pressed_at := p_pressed_at;
    END IF;
  ELSE
    v_pressed_at := v_now;
  END IF;

  -- 1. Idempoten per client_request_id
  IF v_req_id IS NOT NULL THEN
    SELECT * INTO v_row
    FROM public.sos_sessions
    WHERE user_id = v_uid
      AND client_request_id = v_req_id
    LIMIT 1;
    IF FOUND THEN
      RETURN v_row;
    END IF;
  END IF;

  -- 2. Kembalikan sesi aktif yang sudah ada (late-pin sos_public_key bila masih NULL)
  SELECT * INTO v_row
  FROM public.sos_sessions
  WHERE user_id = v_uid
    AND status = 'active'
  ORDER BY started_at DESC, id DESC
  LIMIT 1;

  IF FOUND THEN
    IF v_row.sos_public_key IS NULL AND v_pub IS NOT NULL THEN
      UPDATE public.sos_sessions
      SET sos_public_key = v_pub
      WHERE id = v_row.id
        AND sos_public_key IS NULL
      RETURNING * INTO v_row;
    END IF;
    RETURN v_row;
  END IF;

  -- 3. Insert baru secara atomik (ON CONFLICT DO NOTHING mencegah alert trigger ganda)
  INSERT INTO public.sos_sessions (
    user_id,
    status,
    started_at,
    pressed_at,
    last_seen_at,
    gps_enabled,
    mic_enabled,
    video_enabled,
    sos_public_key,
    client_request_id
  ) VALUES (
    v_uid,
    'active',
    v_now,
    v_pressed_at,
    v_now,
    COALESCE(p_gps, true),
    COALESCE(p_mic, false),
    COALESCE(p_video, false),
    v_pub,
    v_req_id
  )
  ON CONFLICT DO NOTHING
  RETURNING * INTO v_row;

  IF FOUND THEN
    RETURN v_row;
  END IF;

  -- 4. Balapan konkuren: baca kembali baris pemenang
  IF v_req_id IS NOT NULL THEN
    SELECT * INTO v_row
    FROM public.sos_sessions
    WHERE user_id = v_uid
      AND client_request_id = v_req_id
    LIMIT 1;
    IF FOUND THEN
      RETURN v_row;
    END IF;
  END IF;

  SELECT * INTO v_row
  FROM public.sos_sessions
  WHERE user_id = v_uid
    AND status = 'active'
  ORDER BY started_at DESC, id DESC
  LIMIT 1;

  RETURN v_row;
END;
$$;

REVOKE ALL ON FUNCTION public.start_sos(boolean, boolean, boolean, text, text, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.start_sos(boolean, boolean, boolean, text, text, timestamptz) TO authenticated;

-- ============================================================================
-- 6. RPC heartbeat_sos tanpa koordinat (memperbarui last_seen_at saja)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.heartbeat_sos(
  p_session_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_status text;
  v_reason text;
  v_last_seen timestamptz;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  UPDATE public.sos_sessions
  SET last_seen_at = now()
  WHERE id = p_session_id
    AND user_id = v_uid
    AND status = 'active'
  RETURNING status, ended_reason, last_seen_at
  INTO v_status, v_reason, v_last_seen;

  IF FOUND THEN
    RETURN jsonb_build_object(
      'updated', true,
      'status', v_status,
      'ended_reason', v_reason,
      'last_seen_at', v_last_seen
    );
  END IF;

  SELECT status, ended_reason, last_seen_at
  INTO v_status, v_reason, v_last_seen
  FROM public.sos_sessions
  WHERE id = p_session_id
    AND user_id = v_uid;

  IF FOUND THEN
    RETURN jsonb_build_object(
      'updated', false,
      'status', v_status,
      'ended_reason', v_reason,
      'last_seen_at', v_last_seen
    );
  END IF;

  RETURN jsonb_build_object(
    'updated', false,
    'status', 'not_found',
    'ended_reason', NULL,
    'last_seen_at', NULL
  );
END;
$$;

REVOKE ALL ON FUNCTION public.heartbeat_sos(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.heartbeat_sos(uuid) TO authenticated;

-- ============================================================================
-- 7. Perbarui auto_end_stale_sos_sessions memakai last_seen_at + ping terakhir
-- ============================================================================
CREATE OR REPLACE FUNCTION public.auto_end_stale_sos_sessions(
  p_idle_minutes integer DEFAULT 30,
  p_max_hours integer DEFAULT 12
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ended_count integer := 0;
BEGIN
  UPDATE public.sos_sessions s
  SET
    status = 'auto_ended',
    ended_at = now(),
    ended_reason = CASE
      WHEN s.started_at < now() - make_interval(hours => p_max_hours)
        THEN 'auto_ended_max_duration'
      ELSE 'auto_ended_idle'
    END
  WHERE s.status = 'active'
    AND (
      GREATEST(
        COALESCE(s.last_seen_at, s.started_at),
        COALESCE(
          (
            SELECT MAX(lp."timestamp")
            FROM public.location_pings lp
            WHERE lp.session_id = s.id
          ),
          s.started_at
        )
      ) < now() - make_interval(mins => p_idle_minutes)
      OR s.started_at < now() - make_interval(hours => p_max_hours)
    );

  GET DIAGNOSTICS v_ended_count = ROW_COUNT;
  RETURN v_ended_count;
END;
$$;

REVOKE ALL ON FUNCTION public.auto_end_stale_sos_sessions(integer, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.auto_end_stale_sos_sessions(integer, integer) TO service_role;

COMMIT;
