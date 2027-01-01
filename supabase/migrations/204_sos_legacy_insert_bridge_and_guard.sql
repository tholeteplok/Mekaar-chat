-- Migration 204: Jembatan sementara INSERT legacy APK untuk public.sos_sessions
-- beserta trigger BEFORE INSERT anti-expiry / clamp pressed_at / paksa owner & status.
-- Basis: feat/protocol-v2-phase5 @ 7a66195f (setelah migrasi 202 & 203 live).
--
-- CATATAN PENCABUTAN (setelah force-update / rollout APK baru tuntas):
--   DROP POLICY IF EXISTS "Users can insert own active SOS sessions (legacy bridge)" ON public.sos_sessions;

BEGIN;

-- ============================================================================
-- 1. Trigger BEFORE INSERT untuk menjaga keamanan INSERT langsung APK lama
-- ============================================================================
CREATE OR REPLACE FUNCTION public.guard_sos_session_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text := COALESCE(current_setting('role', true), '');
  v_uid uuid := auth.uid();
  v_now timestamptz := now();
BEGIN
  -- Cron / postgres / service_role / seeding internal diizinkan tanpa pembatasan.
  IF v_role = 'service_role' OR v_uid IS NULL THEN
    RETURN NEW;
  END IF;

  IF NEW.user_id IS DISTINCT FROM v_uid THEN
    RAISE EXCEPTION 'user_id sesi SOS tidak cocok dengan pengguna aktif'
      USING ERRCODE = 'check_violation';
  END IF;

  IF NEW.status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'status awal sesi SOS harus active'
      USING ERRCODE = 'check_violation';
  END IF;

  IF NEW.ended_at IS NOT NULL OR NEW.ended_reason IS NOT NULL THEN
    RAISE EXCEPTION 'sesi SOS baru tidak boleh memiliki ended_at atau ended_reason'
      USING ERRCODE = 'check_violation';
  END IF;

  -- Paksa timestamp server agar klien tidak dapat memanipulasi idle/max-duration cron.
  NEW.started_at := v_now;
  NEW.last_seen_at := v_now;

  -- Anti-bypass expiry 30 menit & clamp clock skew masa depan.
  IF NEW.pressed_at IS NULL THEN
    NEW.pressed_at := v_now;
  ELSIF NEW.pressed_at < v_now - interval '30 minutes' THEN
    RAISE EXCEPTION 'SOS_REQUEST_EXPIRED'
      USING ERRCODE = 'check_violation';
  ELSIF NEW.pressed_at > v_now + interval '2 minutes' THEN
    NEW.pressed_at := v_now;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_sos_session_insert ON public.sos_sessions;
CREATE TRIGGER trg_guard_sos_session_insert
  BEFORE INSERT ON public.sos_sessions
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_sos_session_insert();

-- ============================================================================
-- 2. Policy jembatan sementara FOR INSERT (DELETE tetap dilarang)
-- ============================================================================
DROP POLICY IF EXISTS "Users can insert own active SOS sessions (legacy bridge)" ON public.sos_sessions;

CREATE POLICY "Users can insert own active SOS sessions (legacy bridge)"
  ON public.sos_sessions
  FOR INSERT
  TO authenticated
  WITH CHECK (
    auth.uid() = user_id
    AND status = 'active'
    AND ended_at IS NULL
    AND ended_reason IS NULL
  );

COMMIT;
