-- ==============================================================================
-- Migration: 187_group_invitations_approval_and_cron.sql
-- Description:
-- Undangan Grup dengan Persetujuan Penerima (saklar terpisah dari chat 1:1).
-- - Kolom baru `profiles.group_invitation_mode` (bawaan 'approved_only') + GRANT UPDATE.
-- - Tabel `public.group_invitations` + RLS (hanya penerima bisa baca pending aktif).
-- - Diff `public.add_group_members(UUID, UUID[])` dari definisi terakhir migrasi 183:
--     * mode 'everyone'      -> langsung aktif (INSERT/re-join joined_at & history_cleared_at = NOW()).
--     * mode 'approved_only' -> buat/refresh undangan pending TANPA baris room_participants aktif.
--     * anggota aktif        -> idempoten, tidak berubah.
-- - `public.create_group_room(...)` memakai `add_group_members` untuk anggota awal.
-- - `public.get_my_pending_group_invitations()`, `accept_group_invitation(UUID)`,
--   `reject_group_invitation(UUID)`.
-- - `public.expire_stale_group_invitations()` + pg_cron job (pola migrasi 159/160).
-- ==============================================================================

BEGIN;

-- 1. Saklar mode undangan grup pada profiles
ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS group_invitation_mode TEXT NOT NULL DEFAULT 'approved_only'
  CHECK (group_invitation_mode IN ('everyone', 'approved_only'));

GRANT UPDATE (group_invitation_mode) ON public.profiles TO authenticated;

-- 2. Tabel undangan grup pending + RLS ketat
CREATE TABLE IF NOT EXISTS public.group_invitations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  room_id UUID NOT NULL REFERENCES public.chat_rooms(id) ON DELETE CASCADE,
  inviter_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  invitee_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  expires_at TIMESTAMPTZ NOT NULL DEFAULT (NOW() + INTERVAL '7 days'),
  CONSTRAINT uq_group_invitations_room_invitee UNIQUE (room_id, invitee_id)
);

CREATE INDEX IF NOT EXISTS idx_group_invitations_invitee_expires
  ON public.group_invitations (invitee_id, expires_at);

ALTER TABLE public.group_invitations ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS group_invitations_invitee_select ON public.group_invitations;
CREATE POLICY group_invitations_invitee_select
  ON public.group_invitations
  FOR SELECT
  TO authenticated
  USING (
    invitee_id = auth.uid()
    AND status = 'pending'
    AND expires_at > NOW()
  );

-- Pastikan terdaftar pada publikasi realtime
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
     AND NOT EXISTS (
       SELECT 1 FROM pg_publication_tables
       WHERE pubname = 'supabase_realtime'
         AND schemaname = 'public'
         AND tablename = 'group_invitations'
     ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.group_invitations;
  END IF;
END $$;

-- 3. Diff add_group_members terhadap definisi terakhir migrasi 183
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
  v_target_mode TEXT;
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
    -- Pastikan profil target ada dan baca saklar mode undangan grup penerima
    SELECT COALESCE(group_invitation_mode, 'approved_only')
    INTO v_target_mode
    FROM public.profiles
    WHERE id = v_target_id;

    IF NOT FOUND THEN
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

    -- Jika sudah aktif: idempoten, lewati tanpa mengubah atau mengundang ulang
    IF FOUND AND v_existing_deleted_at IS NULL THEN
      CONTINUE;
    END IF;

    IF v_target_mode = 'everyone' THEN
      -- Mode langsung: masukkan atau aktifkan kembali seperti migrasi 183
      IF NOT FOUND THEN
        INSERT INTO public.room_participants (
          room_id,
          profile_id,
          role,
          invited_by,
          deleted_at,
          joined_at,
          history_cleared_at,
          screenshot_protection_enabled
        )
        VALUES (
          p_room_id,
          v_target_id,
          'member',
          v_caller_id,
          NULL,
          NOW(),
          NOW(),
          COALESCE(v_room_screenshot_protection, TRUE)
        )
        ON CONFLICT (room_id, profile_id) DO NOTHING;

        IF FOUND THEN
          v_added_ids := array_append(v_added_ids, v_target_id);
        END IF;
      ELSE
        -- Mantan anggota / dikeluarkan bergabung kembali melalui flag transaksi lokal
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

      -- Bersihkan undangan pending lama bila ada
      DELETE FROM public.group_invitations
      WHERE room_id = p_room_id
        AND invitee_id = v_target_id;
    ELSE
      -- Mode approved_only: buat/refresh undangan pending TANPA baris room_participants aktif
      INSERT INTO public.group_invitations (
        room_id,
        inviter_id,
        invitee_id,
        status,
        created_at,
        expires_at
      )
      VALUES (
        p_room_id,
        v_caller_id,
        v_target_id,
        'pending',
        NOW(),
        NOW() + INTERVAL '7 days'
      )
      ON CONFLICT (room_id, invitee_id) DO UPDATE
      SET inviter_id = EXCLUDED.inviter_id,
          created_at = NOW(),
          expires_at = NOW() + INTERVAL '7 days';
    END IF;
  END LOOP;

  RETURN v_added_ids;
END;
$$;

REVOKE ALL ON FUNCTION public.add_group_members(UUID, UUID[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.add_group_members(UUID, UUID[]) TO authenticated;

-- 4. create_group_room memakai add_group_members untuk anggota awal
CREATE OR REPLACE FUNCTION public.create_group_room(
  p_name TEXT,
  p_avatar_url TEXT DEFAULT NULL,
  p_description TEXT DEFAULT NULL,
  p_participant_ids UUID[] DEFAULT '{}'
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_current_user_id UUID := auth.uid();
  v_room_id UUID;
BEGIN
  IF v_current_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

  IF p_name IS NULL OR trim(p_name) = '' THEN
    RAISE EXCEPTION 'Group name is required' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.chat_rooms (
    room_type, name, avatar_url, description, created_by, encryption_version
  )
  VALUES (
    'group', trim(p_name), p_avatar_url, p_description, v_current_user_id, 1
  )
  RETURNING id INTO v_room_id;

  INSERT INTO public.room_participants (
    room_id, profile_id, role, joined_at, screenshot_protection_enabled
  )
  VALUES (
    v_room_id, v_current_user_id, 'owner', NOW(), TRUE
  )
  ON CONFLICT (room_id, profile_id) DO UPDATE
    SET role = 'owner',
        deleted_at = NULL;

  IF p_participant_ids IS NOT NULL AND array_length(p_participant_ids, 1) IS NOT NULL THEN
    PERFORM public.add_group_members(v_room_id, p_participant_ids);
  END IF;

  RETURN v_room_id;
END;
$$;

REVOKE ALL ON FUNCTION public.create_group_room(TEXT, TEXT, TEXT, UUID[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_group_room(TEXT, TEXT, TEXT, UUID[]) TO authenticated;

-- 5. Daftar undangan grup pending milik penerima (auth.uid())
CREATE OR REPLACE FUNCTION public.get_my_pending_group_invitations()
RETURNS TABLE (
  id UUID,
  room_id UUID,
  group_name TEXT,
  group_avatar_url TEXT,
  inviter_id UUID,
  inviter_name TEXT,
  inviter_username TEXT,
  inviter_avatar_url TEXT,
  created_at TIMESTAMPTZ,
  expires_at TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
BEGIN
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  SELECT
    gi.id,
    gi.room_id,
    COALESCE(cr.name, 'Grup') AS group_name,
    cr.avatar_url AS group_avatar_url,
    gi.inviter_id,
    COALESCE(NULLIF(p.display_name, ''), NULLIF(p.full_name, ''), p.username, 'Anggota') AS inviter_name,
    COALESCE(p.username, '') AS inviter_username,
    p.avatar_url AS inviter_avatar_url,
    gi.created_at,
    gi.expires_at
  FROM public.group_invitations gi
  JOIN public.chat_rooms cr ON cr.id = gi.room_id AND cr.room_type = 'group'
  LEFT JOIN public.profiles p ON p.id = gi.inviter_id
  WHERE gi.invitee_id = v_caller_id
    AND gi.status = 'pending'
    AND gi.expires_at > NOW()
  ORDER BY gi.created_at DESC;
END;
$$;

REVOKE ALL ON FUNCTION public.get_my_pending_group_invitations() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_pending_group_invitations() TO authenticated;

-- 6. Terima undangan grup (hanya penerima, belum kedaluwarsa)
CREATE OR REPLACE FUNCTION public.accept_group_invitation(
  p_invitation_id UUID
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
  v_room_id UUID;
  v_inviter_id UUID;
  v_invitee_id UUID;
  v_expires_at TIMESTAMPTZ;
  v_room_sp BOOLEAN;
  v_existing_deleted_at TIMESTAMPTZ;
BEGIN
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

  SELECT room_id, inviter_id, invitee_id, expires_at
  INTO v_room_id, v_inviter_id, v_invitee_id, v_expires_at
  FROM public.group_invitations
  WHERE id = p_invitation_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Undangan grup tidak ditemukan' USING ERRCODE = 'P0002';
  END IF;

  IF v_invitee_id <> v_caller_id THEN
    RAISE EXCEPTION 'Akses ditolak: Anda bukan penerima undangan ini.'
      USING ERRCODE = '42501';
  END IF;

  IF v_expires_at <= NOW() THEN
    DELETE FROM public.group_invitations WHERE id = p_invitation_id;
    RAISE EXCEPTION 'Undangan grup sudah kedaluwarsa.' USING ERRCODE = 'P0002';
  END IF;

  SELECT screenshot_protection_enabled
  INTO v_room_sp
  FROM public.chat_rooms
  WHERE id = v_room_id AND room_type = 'group'
  FOR SHARE;

  IF NOT FOUND THEN
    DELETE FROM public.group_invitations WHERE id = p_invitation_id;
    RAISE EXCEPTION 'Grup tidak ditemukan' USING ERRCODE = 'P0002';
  END IF;

  SELECT deleted_at
  INTO v_existing_deleted_at
  FROM public.room_participants
  WHERE room_id = v_room_id AND profile_id = v_caller_id
  FOR UPDATE;

  IF NOT FOUND THEN
    INSERT INTO public.room_participants (
      room_id,
      profile_id,
      role,
      invited_by,
      deleted_at,
      joined_at,
      history_cleared_at,
      screenshot_protection_enabled
    )
    VALUES (
      v_room_id,
      v_caller_id,
      'member',
      v_inviter_id,
      NULL,
      NOW(),
      NOW(),
      COALESCE(v_room_sp, TRUE)
    )
    ON CONFLICT (room_id, profile_id) DO NOTHING;
  ELSIF v_existing_deleted_at IS NOT NULL THEN
    PERFORM set_config('mekaar.in_add_group_members_rpc', 'on', true);
    BEGIN
      UPDATE public.room_participants
      SET deleted_at = NULL,
          role = 'member',
          invited_by = v_inviter_id,
          joined_at = NOW(),
          history_cleared_at = NOW(),
          screenshot_protection_enabled = COALESCE(v_room_sp, TRUE)
      WHERE room_id = v_room_id
        AND profile_id = v_caller_id
        AND deleted_at IS NOT NULL;
    EXCEPTION WHEN OTHERS THEN
      PERFORM set_config('mekaar.in_add_group_members_rpc', 'off', true);
      RAISE;
    END;
    PERFORM set_config('mekaar.in_add_group_members_rpc', 'off', true);
  END IF;

  DELETE FROM public.group_invitations WHERE id = p_invitation_id;
  RETURN v_room_id;
END;
$$;

REVOKE ALL ON FUNCTION public.accept_group_invitation(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.accept_group_invitation(UUID) TO authenticated;

-- 7. Tolak undangan grup (hanya penerima; hapus tanpa jejak ke pengundang)
CREATE OR REPLACE FUNCTION public.reject_group_invitation(
  p_invitation_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
  v_invitee_id UUID;
BEGIN
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

  SELECT invitee_id
  INTO v_invitee_id
  FROM public.group_invitations
  WHERE id = p_invitation_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Undangan grup tidak ditemukan' USING ERRCODE = 'P0002';
  END IF;

  IF v_invitee_id <> v_caller_id THEN
    RAISE EXCEPTION 'Akses ditolak: Anda bukan penerima undangan ini.'
      USING ERRCODE = '42501';
  END IF;

  DELETE FROM public.group_invitations WHERE id = p_invitation_id;
END;
$$;

REVOKE ALL ON FUNCTION public.reject_group_invitation(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reject_group_invitation(UUID) TO authenticated;

-- 8. Pembersih kedaluwarsa 7 hari + pg_cron (pola migrasi 159/160)
CREATE OR REPLACE FUNCTION public.expire_stale_group_invitations()
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_deleted INTEGER;
BEGIN
  DELETE FROM public.group_invitations
  WHERE status = 'pending'
    AND expires_at <= NOW();

  GET DIAGNOSTICS v_deleted = ROW_COUNT;
  RETURN v_deleted;
END;
$$;

REVOKE ALL ON FUNCTION public.expire_stale_group_invitations() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.expire_stale_group_invitations() TO service_role;

DO $cron_assert$
DECLARE
  v_job RECORD;
  v_expected_schedule CONSTANT TEXT := '23 * * * *';
  v_expected_command  CONSTANT TEXT := 'SELECT public.expire_stale_group_invitations();';
BEGIN
  IF EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pg_cron') THEN
    CREATE EXTENSION IF NOT EXISTS pg_cron;
  END IF;

  IF to_regclass('cron.job') IS NULL THEN
    RAISE EXCEPTION 'MIGRASI 187 ASSERT GAGAL: tabel cron.job tidak tersedia di instance target.';
  END IF;

  SELECT jobid, jobname, schedule, command, active, username
  INTO v_job
  FROM cron.job
  WHERE jobname = 'expire_stale_group_invitations_job'
  LIMIT 1;

  IF NOT FOUND THEN
    IF to_regprocedure('cron.schedule(text,text,text)') IS NOT NULL THEN
      PERFORM cron.schedule(
        'expire_stale_group_invitations_job',
        v_expected_schedule,
        v_expected_command
      );
    ELSE
      INSERT INTO cron.job (jobname, schedule, command, username, active)
      VALUES (
        'expire_stale_group_invitations_job',
        v_expected_schedule,
        v_expected_command,
        'postgres',
        true
      );
    END IF;
  ELSIF v_job.active IS DISTINCT FROM true
        OR v_job.schedule IS DISTINCT FROM v_expected_schedule
        OR v_job.command IS DISTINCT FROM v_expected_command
        OR COALESCE(v_job.username, '') NOT IN ('postgres', 'supabase_admin') THEN
    UPDATE cron.job
    SET schedule = v_expected_schedule,
        command = v_expected_command,
        username = CASE
          WHEN COALESCE(username, '') IN ('postgres', 'supabase_admin') THEN username
          ELSE 'postgres'
        END,
        active = true
    WHERE jobid = v_job.jobid;
  END IF;
END
$cron_assert$;

COMMIT;
