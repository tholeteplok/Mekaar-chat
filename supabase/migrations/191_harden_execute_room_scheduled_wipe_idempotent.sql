-- ==============================================================================
-- Migration: 191_harden_execute_room_scheduled_wipe_idempotent.sql
--
-- Menutup akar masalah Multi-Caller Leapfrog pada `execute_room_scheduled_wipe`:
-- Sebelumnya, RPC tidak mengunci baris `chat_rooms` (`FOR UPDATE`) dan tidak
-- memeriksa `scheduled_wipe_target_at <= now()`. Akibatnya ketika `pg_cron`
-- 1 menit (migrasi 184) dan klien (commit `cb299709`) sama-sama memanggil RPC
-- untuk jadwal yang sudah jatuh tempo, `scheduled_wipe_target_at` maju berkali-kali
-- (+1 hari per panggilan), melewati jadwal hari berikutnya.
--
-- Perbaikan:
-- 1. Kunci baris `chat_rooms` dengan `FOR UPDATE`.
-- 2. Guard jatuh tempo idempoten: jika mode 'off' atau target NULL atau > now(),
--    langsung RETURN 0 tanpa menghapus pesan atau memajukan jadwal.
-- 3. Cutoff presisi: hapus hanya messages & calls dengan `created_at <= v_target_at`
--    (tidak menyapu pesan baru yang masuk sesudah target).
-- 4. Mode 'daily': majukan `v_next_target` dengan loop `WHILE v_next_target <= now()`
--    agar mendarat tepat di siklus harian mendatang terdekat.
-- 5. Pertahankan guard keanggotaan, Legal Hold, dan REVOKE/GRANT penuh.
-- ==============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.execute_room_scheduled_wipe(p_room_id UUID)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deleted_count INTEGER := 0;
  v_mode VARCHAR(20);
  v_time TIME;
  v_target_at TIMESTAMPTZ;
  v_next_target TIMESTAMPTZ;
BEGIN
  -- Verifikasi pemanggil atau sistem
  IF auth.uid() IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.room_participants
    WHERE room_id = p_room_id
      AND profile_id = auth.uid()
      AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Akses ditolak: Anda bukan anggota ruangan ini'
      USING ERRCODE = '42501';
  END IF;

  -- LEGAL HOLD GUARD: Jangan hapus riwayat jika ada partisipan dalam status penahanan hukum
  IF EXISTS (
    SELECT 1 FROM public.room_participants rp
    JOIN public.profiles p ON p.id = rp.profile_id
    WHERE rp.room_id = p_room_id AND p.legal_hold_active = true
  ) THEN
    IF auth.uid() IS NOT NULL THEN
      RAISE EXCEPTION 'LEGAL_HOLD_BLOCKED: Pembersihan diblokir karena ada peserta dalam penahanan hukum.';
    END IF;
    RETURN 0;
  END IF;

  -- Kunci baris room & baca jadwal saat ini secara atomik
  SELECT scheduled_wipe_mode, scheduled_wipe_time, scheduled_wipe_target_at
  INTO v_mode, v_time, v_target_at
  FROM public.chat_rooms
  WHERE id = p_room_id
  FOR UPDATE;

  -- Guard jatuh tempo idempoten (cegah multi-caller leapfrog)
  IF NOT FOUND
     OR COALESCE(v_mode, 'off') = 'off'
     OR v_target_at IS NULL
     OR v_target_at > now() THEN
    RETURN 0;
  END IF;

  -- Hapus hanya pesan & riwayat panggilan sampai batas v_target_at
  DELETE FROM public.messages
  WHERE room_id = p_room_id
    AND created_at <= v_target_at;
  GET DIAGNOSTICS v_deleted_count = ROW_COUNT;

  DELETE FROM public.calls
  WHERE room_id = p_room_id
    AND created_at <= v_target_at;

  IF v_mode = 'one_shot' THEN
    UPDATE public.chat_rooms
    SET scheduled_wipe_mode = 'off',
        scheduled_wipe_time = NULL,
        scheduled_wipe_target_at = NULL
    WHERE id = p_room_id;
  ELSIF v_mode = 'daily' THEN
    v_next_target := v_target_at + INTERVAL '1 day';
    WHILE v_next_target <= now() LOOP
      v_next_target := v_next_target + INTERVAL '1 day';
    END LOOP;
    UPDATE public.chat_rooms
    SET scheduled_wipe_target_at = v_next_target
    WHERE id = p_room_id;
  END IF;

  RETURN v_deleted_count;
END;
$$;

REVOKE ALL ON FUNCTION public.execute_room_scheduled_wipe(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.execute_room_scheduled_wipe(UUID) TO authenticated, service_role;

COMMIT;
