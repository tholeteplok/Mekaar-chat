-- Migration 205: Pengerasan jembatan INSERT legacy APK (migrasi 204):
--   1. Pastikan policy FOR ALL lama benar-benar dicabut di rantai migrasi.
--   2. Tolak baris legacy dengan pressed_at NULL namun started_at sudah > 30 menit
--      SEBELUM menimpa started_at := now().
--   3. Normalisasi sos_public_key kosong/whitespace menjadi NULL agar tidak mengunci pin.
--
-- BATAS JUJUR JEMBATAN LEGACY:
--   Jika klien APK pra-202 membangun ulang payload dari nol saat flush tanpa
--   menyertakan `pressed_at` maupun `started_at` asli, server tidak memiliki bukti
--   umur permintaan dan memperlakukannya sebagai `now()`. Karena itu policy jembatan
--   INSERT ini bersifat sementara dan WAJIB dicabut sesudah force-update/rollout tuntas:
--     DROP POLICY IF EXISTS "Users can insert own active SOS sessions (legacy bridge)" ON public.sos_sessions;

BEGIN;

-- 1. Cabut policy FOR ALL lama secara eksplisit (idempoten).
DROP POLICY IF EXISTS "Users can manage own SOS sessions" ON public.sos_sessions;

-- 2. Perkuat guard_sos_session_insert()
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

  -- Normalisasi sos_public_key kosong/spasi -> NULL agar tidak mengunci late-pin.
  NEW.sos_public_key := NULLIF(btrim(COALESCE(NEW.sos_public_key, '')), '');

  -- Tolak antrean legacy dengan pressed_at NULL namun started_at sudah > 30 menit
  -- SEBELUM menimpa started_at := v_now.
  IF NEW.pressed_at IS NULL
     AND NEW.started_at IS NOT NULL
     AND NEW.started_at < v_now - interval '30 minutes' THEN
    RAISE EXCEPTION 'SOS_REQUEST_EXPIRED'
      USING ERRCODE = 'check_violation';
  END IF;

  -- Anti-bypass expiry 30 menit & clamp clock skew masa depan pada pressed_at eksplisit.
  IF NEW.pressed_at IS NULL THEN
    NEW.pressed_at := v_now;
  ELSIF NEW.pressed_at < v_now - interval '30 minutes' THEN
    RAISE EXCEPTION 'SOS_REQUEST_EXPIRED'
      USING ERRCODE = 'check_violation';
  ELSIF NEW.pressed_at > v_now + interval '2 minutes' THEN
    NEW.pressed_at := v_now;
  END IF;

  -- Paksa timestamp server agar klien tidak dapat memanipulasi idle/max-duration cron.
  NEW.started_at := v_now;
  NEW.last_seen_at := v_now;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_sos_session_insert ON public.sos_sessions;
CREATE TRIGGER trg_guard_sos_session_insert
  BEFORE INSERT ON public.sos_sessions
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_sos_session_insert();

COMMIT;
