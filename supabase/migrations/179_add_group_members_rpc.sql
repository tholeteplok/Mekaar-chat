-- ==============================================================================
-- Migration: 179_add_group_members_rpc.sql
-- Description:
-- 1. RPC `add_group_members(p_room_id UUID, p_profile_ids UUID[]) RETURNS UUID[]`
--    SECURITY DEFINER untuk menambah anggota grup yang sudah ada (dan
--    menghidupkan kembali mantan anggota secara aman), karena grant UPDATE
--    kolom `role` & `invited_by` pada `room_participants` sudah dicabut sejak
--    migrasi 103.
-- 2. Menegakkan `chat_rooms.members_can_invite` di sisi server bagi anggota
--    biasa.
-- 3. Menyaring target yang saling memblokir (`public.user_blocks`).
-- 4. Mengikuti kebijakan `chat_rooms.screenshot_protection_enabled` (migrasi 170)
--    dan menyetel `history_cleared_at = NOW()` + `joined_at = NOW()` saat
--    mantan anggota bergabung kembali.
-- 5. Mengembalikan `UUID[]` berisi HANYA anggota yang benar-benar menjadi aktif
--    (tidak mengunci alur undangan grup pending / T3 di masa depan).
-- ==============================================================================

CREATE OR REPLACE FUNCTION public.add_group_members(
  p_room_id UUID,
  p_profile_ids UUID[]
)
RETURNS UUID[]
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
  v_room_type TEXT;
  v_members_can_invite BOOLEAN;
  v_room_screenshot_protection BOOLEAN;
  v_caller_role TEXT;
  v_target_id UUID;
  v_existing_deleted_at TIMESTAMPTZ;
  v_added_ids UUID[] := ARRAY[]::UUID[];
BEGIN
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

  IF p_room_id IS NULL THEN
    RAISE EXCEPTION 'Room tidak valid' USING ERRCODE = '22023';
  END IF;

  SELECT room_type, members_can_invite, screenshot_protection_enabled
  INTO v_room_type, v_members_can_invite, v_room_screenshot_protection
  FROM public.chat_rooms
  WHERE id = p_room_id
  FOR SHARE;

  IF NOT FOUND OR v_room_type <> 'group' THEN
    RAISE EXCEPTION 'Grup tidak ditemukan' USING ERRCODE = 'P0002';
  END IF;

  SELECT role
  INTO v_caller_role
  FROM public.room_participants
  WHERE room_id = p_room_id
    AND profile_id = v_caller_id
    AND deleted_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Grup tidak ditemukan atau Anda bukan peserta aktif'
      USING ERRCODE = 'P0002';
  END IF;

  IF v_caller_role NOT IN ('owner', 'admin')
     AND NOT COALESCE(v_members_can_invite, FALSE) THEN
    RAISE EXCEPTION 'Akses ditolak: Anda tidak memiliki izin untuk menambahkan anggota.'
      USING ERRCODE = '42501';
  END IF;

  IF p_profile_ids IS NULL OR array_length(p_profile_ids, 1) IS NULL THEN
    RETURN v_added_ids;
  END IF;

  FOR v_target_id IN
    SELECT DISTINCT uid
    FROM unnest(p_profile_ids) AS uid
    WHERE uid IS NOT NULL
      AND uid <> v_caller_id
  LOOP
    -- Pastikan profil target ada
    IF NOT EXISTS (
      SELECT 1 FROM public.profiles WHERE id = v_target_id
    ) THEN
      CONTINUE;
    END IF;

    -- Saring relasi saling blokir dua arah terhadap pemanggil
    IF EXISTS (
      SELECT 1
      FROM public.user_blocks ub
      WHERE (ub.blocker_id = v_caller_id AND ub.blocked_id = v_target_id)
         OR (ub.blocker_id = v_target_id AND ub.blocked_id = v_caller_id)
    ) THEN
      CONTINUE;
    END IF;

    -- Cek apakah sudah pernah terdaftar di room_participants (lock baris bila ada)
    SELECT deleted_at
    INTO v_existing_deleted_at
    FROM public.room_participants
    WHERE room_id = p_room_id
      AND profile_id = v_target_id
    FOR UPDATE;

    IF NOT FOUND THEN
      INSERT INTO public.room_participants (
        room_id,
        profile_id,
        role,
        invited_by,
        deleted_at,
        screenshot_protection_enabled
      )
      VALUES (
        p_room_id,
        v_target_id,
        'member',
        v_caller_id,
        NULL,
        COALESCE(v_room_screenshot_protection, TRUE)
      )
      ON CONFLICT (room_id, profile_id) DO NOTHING;

      IF FOUND THEN
        v_added_ids := array_append(v_added_ids, v_target_id);
      END IF;
    ELSIF v_existing_deleted_at IS NOT NULL THEN
      -- Mantan anggota bergabung kembali: kosongkan deleted_at, reset role ke member,
      -- majukan joined_at & history_cleared_at agar tidak membaca riwayat selama ia keluar,
      -- serta ikuti kebijakan screenshot_protection_enabled milik room.
      UPDATE public.room_participants
      SET deleted_at = NULL,
          role = 'member',
          invited_by = v_caller_id,
          joined_at = NOW(),
          history_cleared_at = NOW(),
          screenshot_protection_enabled = COALESCE(v_room_screenshot_protection, TRUE)
      WHERE room_id = p_room_id
        AND profile_id = v_target_id
        AND deleted_at IS NOT NULL;

      IF FOUND THEN
        v_added_ids := array_append(v_added_ids, v_target_id);
      END IF;
    END IF;
    -- Jika sudah aktif (deleted_at IS NULL): idempoten, lewati tanpa masuk v_added_ids.
  END LOOP;

  RETURN v_added_ids;
END;
$$;

REVOKE ALL ON FUNCTION public.add_group_members(UUID, UUID[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.add_group_members(UUID, UUID[]) TO authenticated;
