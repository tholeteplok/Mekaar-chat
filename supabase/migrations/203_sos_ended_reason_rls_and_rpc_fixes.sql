-- Migration 203: Perbaikan P0 CHECK ended_reason, Idempotensi vs Expiry start_sos,
-- Anti-Composite-NULL, Persempit RLS sos_sessions, dan Guard last_seen_at
-- Basis: feat/protocol-v2-phase5 @ 5757a4c7
-- Tidak mengubah migrasi 202 (sudah live) maupun 196.

BEGIN;

-- ============================================================================
-- 1. P0: Perluas CHECK constraint ended_reason pada public.sos_sessions
-- ============================================================================
DO $$
DECLARE
  r RECORD;
BEGIN
  FOR r IN
    SELECT c.conname
    FROM pg_constraint c
    WHERE c.conrelid = 'public.sos_sessions'::regclass
      AND c.contype = 'c'
      AND pg_get_constraintdef(c.oid) ILIKE '%ended_reason%'
  LOOP
    EXECUTE format('ALTER TABLE public.sos_sessions DROP CONSTRAINT IF EXISTS %I', r.conname);
  END LOOP;
END
$$;

ALTER TABLE public.sos_sessions
  ADD CONSTRAINT sos_sessions_ended_reason_check
  CHECK (
    ended_reason IS NULL OR ended_reason IN (
      'manual',
      'timer',
      'inactivity',
      'deduped_migration',
      'auto_ended_idle',
      'auto_ended_max_duration',
      'cancelled_after_dispatch',
      'renew_signature'
    )
  );

-- ============================================================================
-- 2. P1-5: Persempit RLS pemilik sos_sessions (hapus policy FOR ALL)
--          Pembuatan sesi wajib via RPC start_sos; DELETE pengguna dilarang.
-- ============================================================================
DROP POLICY IF EXISTS "Users can manage own SOS sessions" ON public.sos_sessions;
DROP POLICY IF EXISTS "Users can view own SOS sessions" ON public.sos_sessions;
DROP POLICY IF EXISTS "Users can update own SOS sessions" ON public.sos_sessions;

CREATE POLICY "Users can view own SOS sessions"
  ON public.sos_sessions
  FOR SELECT
  TO authenticated
  USING (auth.uid() = user_id);

CREATE POLICY "Users can update own SOS sessions"
  ON public.sos_sessions
  FOR UPDATE
  TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- ============================================================================
-- 3. P1-5: Perkuat guard_sos_session_update() terhadap manipulasi last_seen_at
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

    -- Cegah manipulasi last_seen_at ke masa depan atau mundur untuk mengalahkan idle cron.
    IF NEW.last_seen_at IS DISTINCT FROM OLD.last_seen_at THEN
      IF NEW.last_seen_at IS NULL
         OR NEW.last_seen_at > now() + interval '1 minute'
         OR (OLD.last_seen_at IS NOT NULL AND NEW.last_seen_at < OLD.last_seen_at) THEN
        RAISE EXCEPTION 'last_seen_at sesi SOS tidak valid'
          USING ERRCODE = 'check_violation';
      END IF;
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

-- ============================================================================
-- 4. P1-1, P1-2, P1-6: Perbaiki RPC start_sos
--    - Idempotensi diperiksa SEBELUM expiry 30 menit.
--    - Jangan kembalikan baris terminal sebagai aktif (tolak SOS_REQUEST_ALREADY_TERMINAL).
--    - Anti composite-NULL pada late-pin maupun balapan konkuren.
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
  v_updated public.sos_sessions;
  v_attempt integer := 0;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- 1. P1-1: Idempotensi client_request_id SEBELUM cek expiry.
  IF v_req_id IS NOT NULL THEN
    SELECT * INTO v_row
    FROM public.sos_sessions
    WHERE user_id = v_uid
      AND client_request_id = v_req_id
    LIMIT 1;
    IF FOUND THEN
      IF v_row.status = 'active' THEN
        RETURN v_row;
      END IF;
      RAISE EXCEPTION 'SOS_REQUEST_ALREADY_TERMINAL'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  -- 2. Kembalikan sesi aktif yang sudah ada (late-pin aman tanpa composite NULL).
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
        AND status = 'active'
        AND sos_public_key IS NULL
      RETURNING * INTO v_updated;

      IF FOUND THEN
        RETURN v_updated;
      END IF;

      -- P1-6: bila late-pin tidak mengembalikan baris, baca ulang sesi aktif jika masih ada.
      SELECT * INTO v_updated
      FROM public.sos_sessions
      WHERE id = v_row.id
        AND status = 'active'
      LIMIT 1;
      IF FOUND THEN
        RETURN v_updated;
      END IF;
    ELSE
      RETURN v_row;
    END IF;
  END IF;

  -- 3. Expiry 30 menit hanya diperiksa saat akan membuat sesi baru.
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

  -- 4. P1-6: Insert atomik dengan retry loop agar tidak pernah mengembalikan composite NULL.
  LOOP
    v_attempt := v_attempt + 1;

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

    IF FOUND AND v_row.id IS NOT NULL THEN
      RETURN v_row;
    END IF;

    -- Balapan konkuren: cek sesi aktif pemenang.
    SELECT * INTO v_row
    FROM public.sos_sessions
    WHERE user_id = v_uid
      AND status = 'active'
    ORDER BY started_at DESC, id DESC
    LIMIT 1;

    IF FOUND AND v_row.id IS NOT NULL THEN
      RETURN v_row;
    END IF;

    -- Cek apakah client_request_id ini sudah terminal.
    IF v_req_id IS NOT NULL THEN
      SELECT * INTO v_row
      FROM public.sos_sessions
      WHERE user_id = v_uid
        AND client_request_id = v_req_id
      LIMIT 1;
      IF FOUND THEN
        IF v_row.status = 'active' THEN
          RETURN v_row;
        END IF;
        RAISE EXCEPTION 'SOS_REQUEST_ALREADY_TERMINAL'
          USING ERRCODE = 'check_violation';
      END IF;
    END IF;

    EXIT WHEN v_attempt >= 2;
  END LOOP;

  RAISE EXCEPTION 'SOS_START_CONFLICT_RETRY'
    USING ERRCODE = 'serialization_failure';
END;
$$;

REVOKE ALL ON FUNCTION public.start_sos(boolean, boolean, boolean, text, text, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.start_sos(boolean, boolean, boolean, text, text, timestamptz) TO authenticated;

COMMIT;
