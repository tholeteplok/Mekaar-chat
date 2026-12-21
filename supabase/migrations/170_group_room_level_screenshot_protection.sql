-- Migration 170: Group room-level screenshot protection policy
-- Nomor 170 dipakai agar tidak bertabrakan dengan migrasi 166-169 di cabang Protokol v2.
--
-- Tujuan:
--   1. Memindahkan sumber kebenaran kebijakan proteksi layar grup ke public.chat_rooms
--      (screenshot_protection_enabled, screenshot_protection_updated_at).
--   2. Backfill grup yang sudah ada dari keadaan efektif peserta aktif saat ini
--      dengan COALESCE(..., TRUE) agar grup dibubarkan / semua peserta terhapus
--      tidak menggagalkan migrasi pada kolom NOT NULL.
--   3. Memperbarui set_room_screenshot_protection & get_room_screenshot_protection
--      di atas definisi migrasi 140 tanpa mengubah bentuk RETURNS TABLE (tanpa DROP FUNCTION).
--   4. Non-grup (1:1 / guardian) tetap memakai perilaku lama persis.
--   5. Untuk grup, get_room_screenshot_protection sengaja mengembalikan
--      protector_count = 0 dan participant_count = 0 agar label klien (termasuk klien lama)
--      jatuh ke "Proteksi ruang aktif" yang jujur dan tidak mengklaim hitungan peserta.

BEGIN;

-- 1. Tambah kolom kebijakan proteksi layar tingkat room di public.chat_rooms
ALTER TABLE public.chat_rooms
  ADD COLUMN IF NOT EXISTS screenshot_protection_enabled BOOLEAN NOT NULL DEFAULT TRUE,
  ADD COLUMN IF NOT EXISTS screenshot_protection_updated_at TIMESTAMPTZ;

-- 2. Backfill grup eksisting dari keadaan efektif peserta aktif (deleted_at IS NULL)
UPDATE public.chat_rooms cr
SET
  screenshot_protection_enabled = COALESCE(agg.effective_enabled, TRUE),
  screenshot_protection_updated_at = agg.latest_updated_at
FROM (
  SELECT
    c.id AS room_id,
    bool_or(rp.screenshot_protection_enabled) AS effective_enabled,
    MAX(rp.screenshot_protection_updated_at) AS latest_updated_at
  FROM public.chat_rooms c
  LEFT JOIN public.room_participants rp
    ON rp.room_id = c.id
   AND rp.deleted_at IS NULL
  WHERE c.room_type = 'group'
  GROUP BY c.id
) agg
WHERE cr.id = agg.room_id
  AND cr.room_type = 'group';

-- 3. Perbarui set_room_screenshot_protection (dibangun di atas migrasi 140)
CREATE OR REPLACE FUNCTION public.set_room_screenshot_protection(
  p_room_id UUID,
  p_enabled BOOLEAN
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_room_type TEXT;
  v_role TEXT;
  updated BOOLEAN;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

  IF p_enabled IS NULL THEN
    RAISE EXCEPTION 'p_enabled must not be null' USING ERRCODE = '22004';
  END IF;

  SELECT cr.room_type, rp.role
  INTO v_room_type, v_role
  FROM public.room_participants rp
  JOIN public.chat_rooms cr ON cr.id = rp.room_id
  WHERE rp.room_id = p_room_id
    AND rp.profile_id = auth.uid()
    AND rp.deleted_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Room participant not found' USING ERRCODE = 'P0002';
  END IF;

  IF v_room_type = 'group' THEN
    IF v_role NOT IN ('owner', 'admin') THEN
      RAISE EXCEPTION 'Only group owner or admin can change screenshot protection'
        USING ERRCODE = '42501';
    END IF;

    UPDATE public.chat_rooms
    SET
      screenshot_protection_enabled = p_enabled,
      screenshot_protection_updated_at = NOW()
    WHERE id = p_room_id
    RETURNING screenshot_protection_enabled INTO updated;

    RETURN updated;
  END IF;

  -- Non-grup (1:1 / guardian): perilaku lama persis (migrasi 140)
  UPDATE public.room_participants
  SET screenshot_protection_enabled = p_enabled
  WHERE room_id = p_room_id
    AND profile_id = auth.uid()
    AND deleted_at IS NULL
  RETURNING screenshot_protection_enabled INTO updated;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Room participant not found' USING ERRCODE = 'P0002';
  END IF;

  RETURN updated;
END;
$$;

-- 4. Perbarui get_room_screenshot_protection (bentuk RETURNS TABLE identik dengan migrasi 140)
CREATE OR REPLACE FUNCTION public.get_room_screenshot_protection(
  p_room_id UUID
)
RETURNS TABLE (
  effective BOOLEAN,
  caller_enabled BOOLEAN,
  protector_count BIGINT,
  participant_count BIGINT,
  last_change TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_room_type TEXT;
  v_room_enabled BOOLEAN;
  v_room_updated_at TIMESTAMPTZ;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

  SELECT
    cr.room_type,
    cr.screenshot_protection_enabled,
    cr.screenshot_protection_updated_at
  INTO
    v_room_type,
    v_room_enabled,
    v_room_updated_at
  FROM public.room_participants rp
  JOIN public.chat_rooms cr ON cr.id = rp.room_id
  WHERE rp.room_id = p_room_id
    AND rp.profile_id = auth.uid()
    AND rp.deleted_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Room participant not found' USING ERRCODE = 'P0002';
  END IF;

  IF v_room_type = 'group' THEN
    -- Hitungan sengaja dinolkan agar label klien (termasuk klien lama) jatuh ke
    -- "Proteksi ruang aktif" tanpa mengklaim seluruh peserta mengaktifkan secara pribadi.
    RETURN QUERY
    SELECT
      v_room_enabled,
      v_room_enabled,
      0::BIGINT,
      0::BIGINT,
      v_room_updated_at;
    RETURN;
  END IF;

  -- Non-grup (1:1 / guardian): perilaku lama persis (migrasi 140)
  RETURN QUERY
  SELECT
    COALESCE(bool_or(rp.screenshot_protection_enabled), TRUE),
    COALESCE(
      bool_or(rp.screenshot_protection_enabled)
        FILTER (WHERE rp.profile_id = auth.uid()),
      TRUE
    ),
    COUNT(*) FILTER (WHERE rp.screenshot_protection_enabled),
    COUNT(*)::BIGINT,
    MAX(rp.screenshot_protection_updated_at)
  FROM public.room_participants rp
  WHERE rp.room_id = p_room_id
    AND rp.deleted_at IS NULL;
END;
$$;

-- 5. Hak akses RPC (tetap persis seperti migrasi 140)
REVOKE ALL ON FUNCTION public.set_room_screenshot_protection(UUID, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_room_screenshot_protection(UUID, BOOLEAN) TO authenticated;

REVOKE ALL ON FUNCTION public.get_room_screenshot_protection(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_room_screenshot_protection(UUID) TO authenticated;

COMMIT;
