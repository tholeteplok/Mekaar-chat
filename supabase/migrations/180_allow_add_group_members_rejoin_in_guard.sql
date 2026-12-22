-- ==============================================================================
-- Migration: 180_allow_add_group_members_rejoin_in_guard.sql
-- Description:
-- Migrasi 142 menghapus bypass `current_user = 'postgres'` dari trigger
-- `guard_room_participants_role_escalation()`. Akibatnya, saat RPC
-- `public.add_group_members` (migrasi 179) dipanggil oleh admin atau member
-- (ketika `members_can_invite = TRUE`) untuk menghidupkan kembali mantan
-- anggota (`UPDATE ... SET deleted_at = NULL, role = 'member', invited_by = ...`),
-- `auth.uid()` tetap UUID pemanggil sehingga trigger menolak dengan 42501.
--
-- Perbaikan minimal tanpa melemahkan proteksi migrasi 142:
-- 1. Tambahkan pengecualian sempit berbasis flag transaksi lokal
--    `mekaar.in_add_group_members_rpc = 'on'` khusus transisi re-join
--    (`OLD.deleted_at IS NOT NULL`, `NEW.deleted_at IS NULL`, `NEW.role = 'member'`,
--    `room_id` & `profile_id` tetap sama).
-- 2. Set dan reset flag tersebut di sekeliling `UPDATE` re-join pada
--    `public.add_group_members(UUID, UUID[])`.
-- ==============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.guard_room_participants_role_escalation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role text := auth.role();
  v_is_owner boolean := false;
  v_is_group boolean := false;
  v_is_active_admin boolean := false;
BEGIN
  IF COALESCE(v_role, '') = 'service_role' OR auth.uid() IS NULL THEN
    RETURN NEW;
  END IF;

  -- Pengecualian sempit khusus re-join lewat RPC terotorisasi `add_group_members`
  IF current_setting('mekaar.in_add_group_members_rpc', true) = 'on'
     AND OLD.deleted_at IS NOT NULL
     AND NEW.deleted_at IS NULL
     AND NEW.role = 'member'
     AND NEW.room_id = OLD.room_id
     AND NEW.profile_id = OLD.profile_id THEN
    RETURN NEW;
  END IF;

  -- Jika role, invited_by, profile_id, atau room_id mencoba diubah
  IF NEW.role IS DISTINCT FROM OLD.role
     OR NEW.invited_by IS DISTINCT FROM OLD.invited_by
     OR NEW.profile_id IS DISTINCT FROM OLD.profile_id
     OR NEW.room_id IS DISTINCT FROM OLD.room_id THEN

    -- Periksa apakah pemanggil adalah owner aktif dari room bersangkutan
    SELECT EXISTS (
      SELECT 1 FROM public.room_participants
      WHERE room_id = OLD.room_id
        AND profile_id = auth.uid()
        AND role = 'owner'
        AND deleted_at IS NULL
    ) INTO v_is_owner;

    IF NOT v_is_owner THEN
      RAISE EXCEPTION 'Akses ditolak: Peran (role) partisipan obrolan hanya dapat diubah oleh pemilik (owner) grup.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  -- Blind Spot #2: Mantan anggota grup tidak boleh mengaktifkan kembali deleted_at sendiri
  IF OLD.deleted_at IS NOT NULL AND NEW.deleted_at IS NULL THEN
    SELECT EXISTS (
      SELECT 1 FROM public.chat_rooms
      WHERE id = OLD.room_id
        AND room_type = 'group'
    ) INTO v_is_group;

    IF v_is_group THEN
      SELECT EXISTS (
        SELECT 1 FROM public.room_participants
        WHERE room_id = OLD.room_id
          AND profile_id = auth.uid()
          AND role IN ('owner', 'admin')
          AND deleted_at IS NULL
      ) INTO v_is_active_admin;

      IF NOT v_is_active_admin THEN
        RAISE EXCEPTION 'Akses ditolak: Mantan anggota grup tidak dapat mengaktifkan kembali keanggotaannya sendiri.'
          USING ERRCODE = '42501';
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.guard_room_participants_role_escalation() FROM PUBLIC, anon, authenticated;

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
      -- Mantan anggota bergabung kembali melalui flag transaksi lokal sempit
      PERFORM set_config('mekaar.in_add_group_members_rpc', 'on', true);
      BEGIN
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
      EXCEPTION WHEN OTHERS THEN
        PERFORM set_config('mekaar.in_add_group_members_rpc', 'off', true);
        RAISE;
      END;
      PERFORM set_config('mekaar.in_add_group_members_rpc', 'off', true);
    END IF;
    -- Jika sudah aktif (deleted_at IS NULL): idempoten, lewati tanpa masuk v_added_ids.
  END LOOP;

  RETURN v_added_ids;
END;
$$;

REVOKE ALL ON FUNCTION public.add_group_members(UUID, UUID[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.add_group_members(UUID, UUID[]) TO authenticated;

COMMIT;
