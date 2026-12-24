-- 186_harden_group_about_owner_admin_only.sql
-- Memperketat izin edit kolom description ("Tentang" grup) khusus owner & admin aktif
-- meskipun members_can_edit_info = TRUE. Maksimal 2.000 karakter.

CREATE OR REPLACE FUNCTION public.update_group_info(
  p_room_id UUID,
  p_name TEXT DEFAULT NULL,
  p_description TEXT DEFAULT NULL,
  p_avatar_url TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller_role TEXT;
  v_members_can_edit BOOLEAN;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Autentikasi diperlukan untuk mengubah info grup.'
      USING ERRCODE = '42501';
  END IF;

  SELECT rp.role, cr.members_can_edit_info
    INTO v_caller_role, v_members_can_edit
  FROM public.room_participants rp
  JOIN public.chat_rooms cr ON cr.id = rp.room_id
  WHERE rp.room_id = p_room_id
    AND rp.profile_id = auth.uid()
    AND rp.deleted_at IS NULL
    AND cr.room_type = 'group';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Akses ditolak: Anda bukan anggota aktif grup ini.'
      USING ERRCODE = '42501';
  END IF;

  -- Perubahan "Tentang" (description) wajib khusus owner & admin.
  IF p_description IS NOT NULL THEN
    IF v_caller_role NOT IN ('owner', 'admin') THEN
      RAISE EXCEPTION 'Akses ditolak: Hanya pemilik atau admin grup yang dapat mengubah tentang grup.'
        USING ERRCODE = '42501';
    END IF;
    IF char_length(trim(p_description)) > 2000 THEN
      RAISE EXCEPTION 'Tentang grup maksimal 2000 karakter.'
        USING ERRCODE = '22023';
    END IF;
  END IF;

  -- Perubahan nama/foto tetap mengikuti members_can_edit_info bila diaktifkan.
  IF (p_name IS NOT NULL OR p_avatar_url IS NOT NULL)
     AND v_caller_role NOT IN ('owner', 'admin')
     AND v_members_can_edit IS NOT TRUE THEN
    RAISE EXCEPTION 'Akses ditolak: Anda tidak memiliki izin untuk mengubah info grup.'
      USING ERRCODE = '42501';
  END IF;

  UPDATE public.chat_rooms
  SET
    name = CASE WHEN p_name IS NOT NULL AND trim(p_name) <> '' THEN trim(p_name) ELSE name END,
    description = CASE
      WHEN p_description IS NULL THEN description
      WHEN trim(p_description) = '' THEN NULL
      ELSE trim(p_description)
    END,
    avatar_url = COALESCE(p_avatar_url, avatar_url),
    updated_at = NOW()
  WHERE id = p_room_id;
END;
$$;

REVOKE ALL ON FUNCTION public.update_group_info(UUID, TEXT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_group_info(UUID, TEXT, TEXT, TEXT) TO authenticated;
