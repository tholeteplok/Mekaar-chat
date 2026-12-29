-- ==============================================================================
-- Migration: 198_wave0_realtime_user_devices_and_call_auth.sql
--
-- Gelombang 0 (Commit 1) — Keamanan produksi segera:
-- 1. Helper aman & bebas oracle: try_parse_uuid(), is_call_pair_unblocked().
-- 2. Policy positif realtime.messages (hapus policy permissive migrasi 67 yang
--    bernilai TRUE untuk seluruh topik non-room_call:, serta perketat sos_stream:
--    dari migrasi 137 dengan ESCAPE '\', exact match UUID, is_user_active()).
-- 3. Cabut tulis langsung (INSERT/UPDATE/DELETE/TRUNCATE) pada public.user_devices
--    dari PUBLIC/anon/authenticated; hapus 3 policy tulis lama migrasi 72.
-- 4. Hardening public.is_call_authorized() bebas oracle: wajib p_caller_id = auth.uid()
--    (kecuali service_role), is_user_active(), join chat_rooms room_type IN
--    ('normal', 'guardian'), dan rate limit 20/menit per pemanggil (return FALSE seragam).
-- ==============================================================================

BEGIN;

-- ── 1. Helper parsing UUID aman (tanpa 22P02 & memungkinkan lookup PK) ────────
CREATE OR REPLACE FUNCTION public.try_parse_uuid(p_text TEXT)
RETURNS UUID
LANGUAGE plpgsql
IMMUTABLE
STRICT
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_text ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    RETURN p_text::UUID;
  END IF;
  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.try_parse_uuid(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.try_parse_uuid(TEXT) TO authenticated, service_role;

-- ── 2. Helper cek blokir dua arah khusus peserta panggilan aktif ──────────────
-- Diperlukan karena public.user_blocks memakai RLS user_blocks_select_own
-- (auth.uid() = blocker_id), sehingga pengecekan langsung di RLS realtime.messages
-- tidak melihat blokir dari sisi pihak yang diblokir.
CREATE OR REPLACE FUNCTION public.is_call_pair_unblocked(p_call_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_caller_id UUID;
  v_receiver_id UUID;
BEGIN
  IF v_uid IS NULL OR p_call_id IS NULL THEN
    RETURN FALSE;
  END IF;

  SELECT c.caller_id, c.receiver_id
  INTO v_caller_id, v_receiver_id
  FROM public.calls c
  WHERE c.id = p_call_id
    AND c.status IN ('calling', 'ringing', 'answered')
    AND (c.caller_id = v_uid OR c.receiver_id = v_uid);

  IF NOT FOUND THEN
    RETURN FALSE;
  END IF;

  RETURN NOT EXISTS (
    SELECT 1
    FROM public.user_blocks ub
    WHERE (ub.blocker_id = v_caller_id AND ub.blocked_id = v_receiver_id)
       OR (ub.blocker_id = v_receiver_id AND ub.blocked_id = v_caller_id)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.is_call_pair_unblocked(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_call_pair_unblocked(UUID) TO authenticated, service_role;

-- ── 3. Policy positif pada realtime.messages ──────────────────────────────────
-- Hapus seluruh policy historis (migrasi 27, 67, 74, 137)
DROP POLICY IF EXISTS "Only room participants can listen to room calls" ON realtime.messages;
DROP POLICY IF EXISTS "Only room participants can send room calls" ON realtime.messages;
DROP POLICY IF EXISTS "Only call participants can listen to room calls" ON realtime.messages;
DROP POLICY IF EXISTS "Only call participants can send room calls" ON realtime.messages;
DROP POLICY IF EXISTS "SOS stream participants can listen" ON realtime.messages;
DROP POLICY IF EXISTS "SOS stream participants can send" ON realtime.messages;

CREATE POLICY "Only call participants can listen to room calls"
ON realtime.messages
FOR SELECT
TO authenticated
USING (
  realtime.topic() LIKE 'room\_call:%' ESCAPE '\'
  AND public.is_user_active()
  AND EXISTS (
    SELECT 1
    FROM public.calls c
    WHERE c.id = public.try_parse_uuid(substring(realtime.topic() FROM 11))
      AND realtime.topic() = ('room_call:' || c.id::text)
      AND c.status IN ('calling', 'ringing', 'answered')
      AND (c.caller_id = auth.uid() OR c.receiver_id = auth.uid())
      AND public.is_call_pair_unblocked(c.id)
  )
);

CREATE POLICY "Only call participants can send room calls"
ON realtime.messages
FOR INSERT
TO authenticated
WITH CHECK (
  realtime.topic() LIKE 'room\_call:%' ESCAPE '\'
  AND public.is_user_active()
  AND EXISTS (
    SELECT 1
    FROM public.calls c
    WHERE c.id = public.try_parse_uuid(substring(realtime.topic() FROM 11))
      AND realtime.topic() = ('room_call:' || c.id::text)
      AND c.status IN ('calling', 'ringing', 'answered')
      AND (c.caller_id = auth.uid() OR c.receiver_id = auth.uid())
      AND public.is_call_pair_unblocked(c.id)
  )
);

CREATE POLICY "SOS stream participants can listen"
ON realtime.messages
FOR SELECT
TO authenticated
USING (
  realtime.topic() LIKE 'sos\_stream:%' ESCAPE '\'
  AND public.is_user_active()
  AND EXISTS (
    SELECT 1
    FROM public.sos_sessions s
    WHERE s.id = public.try_parse_uuid(substring(realtime.topic() FROM 12))
      AND realtime.topic() = ('sos_stream:' || s.id::text)
      AND s.status = 'active'
      AND (
        s.user_id = auth.uid()
        OR public.is_active_unexpired_guardian(s.user_id, auth.uid(), 'media')
      )
  )
);

CREATE POLICY "SOS stream participants can send"
ON realtime.messages
FOR INSERT
TO authenticated
WITH CHECK (
  realtime.topic() LIKE 'sos\_stream:%' ESCAPE '\'
  AND public.is_user_active()
  AND EXISTS (
    SELECT 1
    FROM public.sos_sessions s
    WHERE s.id = public.try_parse_uuid(substring(realtime.topic() FROM 12))
      AND realtime.topic() = ('sos_stream:' || s.id::text)
      AND s.status = 'active'
      AND (
        s.user_id = auth.uid()
        OR public.is_active_unexpired_guardian(s.user_id, auth.uid(), 'media')
      )
  )
);

-- ── 4. Cabut tulis langsung pada public.user_devices ──────────────────────────
DROP POLICY IF EXISTS "Users can insert own devices" ON public.user_devices;
DROP POLICY IF EXISTS "Users can update own devices" ON public.user_devices;
DROP POLICY IF EXISTS "Users can delete own devices" ON public.user_devices;

REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.user_devices FROM PUBLIC, anon, authenticated;
REVOKE SELECT ON TABLE public.user_devices FROM PUBLIC, anon;
GRANT SELECT ON TABLE public.user_devices TO authenticated;
GRANT ALL ON TABLE public.user_devices TO service_role;

-- ── 5. Tabel rate limit & hardening public.is_call_authorized() bebas oracle ──
CREATE TABLE IF NOT EXISTS public.call_auth_rate_limits (
  caller_id UUID PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  window_started_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  attempt_count INTEGER NOT NULL DEFAULT 1
);

ALTER TABLE public.call_auth_rate_limits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.call_auth_rate_limits FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.call_auth_rate_limits TO service_role;

CREATE OR REPLACE FUNCTION public.is_call_authorized(
  p_caller_id UUID,
  p_receiver_id UUID,
  p_room_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role TEXT := COALESCE(auth.role(), '');
  v_uid UUID := auth.uid();
  v_now TIMESTAMPTZ := NOW();
  v_attempt_count INTEGER;
BEGIN
  IF v_role <> 'service_role' THEN
    IF v_uid IS NULL OR NOT public.is_user_active() THEN
      RETURN FALSE;
    END IF;

    INSERT INTO public.call_auth_rate_limits (
      caller_id,
      window_started_at,
      attempt_count
    )
    VALUES (v_uid, v_now, 1)
    ON CONFLICT (caller_id) DO UPDATE SET
      window_started_at = CASE
        WHEN public.call_auth_rate_limits.window_started_at <= (v_now - INTERVAL '1 minute')
          THEN v_now
        ELSE public.call_auth_rate_limits.window_started_at
      END,
      attempt_count = CASE
        WHEN public.call_auth_rate_limits.window_started_at <= (v_now - INTERVAL '1 minute')
          THEN 1
        ELSE public.call_auth_rate_limits.attempt_count + 1
      END
    RETURNING attempt_count INTO v_attempt_count;

    IF v_attempt_count > 20 THEN
      RETURN FALSE;
    END IF;

    IF p_caller_id IS DISTINCT FROM v_uid THEN
      RETURN FALSE;
    END IF;
  END IF;

  IF p_caller_id IS NULL OR p_receiver_id IS NULL OR p_room_id IS NULL THEN
    RETURN FALSE;
  END IF;

  IF p_caller_id = p_receiver_id THEN
    RETURN FALSE;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.user_blocks ub
    WHERE (ub.blocker_id = p_receiver_id AND ub.blocked_id = p_caller_id)
       OR (ub.blocker_id = p_caller_id AND ub.blocked_id = p_receiver_id)
  ) THEN
    RETURN FALSE;
  END IF;

  RETURN EXISTS (
    SELECT 1
    FROM public.chat_rooms cr
    JOIN public.room_participants rp_caller
      ON rp_caller.room_id = cr.id
    JOIN public.room_participants rp_receiver
      ON rp_receiver.room_id = cr.id
    WHERE cr.id = p_room_id
      AND cr.room_type IN ('normal', 'guardian')
      AND rp_caller.profile_id = p_caller_id
      AND rp_caller.deleted_at IS NULL
      AND rp_receiver.profile_id = p_receiver_id
      AND rp_receiver.deleted_at IS NULL
  );
END;
$$;

REVOKE ALL ON FUNCTION public.is_call_authorized(UUID, UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_call_authorized(UUID, UUID, UUID) TO authenticated, service_role;

COMMIT;
