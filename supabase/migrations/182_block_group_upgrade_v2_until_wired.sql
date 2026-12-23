-- ==============================================================================
-- Migration 182: Tolak upgrade ruang grup ke Protokol v2 sampai pipeline pesan
--                grup Protokol v2 dihubungkan ke ChatRepository
--
-- Latar belakang:
-- Audit alur enkripsi grup menemukan bahwa RPC upgrade_room_encryption_v2
-- (definisi migrasi 177) masih mengizinkan owner/admin menaikkan room bertipe
-- 'group' ke encryption_version = 2. Sementara itu, trigger
-- enforce_room_encryption_v2 menolak INSERT dengan encryption_version < 2,
-- padahal ChatRepository masih mengirim pesan grup memakai GroupE2eeService v1.
-- Pagar klien saja tidak menahan pemanggil RPC langsung.
--
-- Dibangun di atas definisi migrasi 177 (tanpa menulis kolom updated_at pada
-- public.chat_rooms).
-- ==============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.upgrade_room_encryption_v2(p_room_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_room_type TEXT;
  v_current_ver INT;
  v_role TEXT;
  v_missing_count INT;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Tidak terotentikasi' USING ERRCODE = '42501';
  END IF;

  SELECT room_type, COALESCE(encryption_version, 0)
  INTO v_room_type, v_current_ver
  FROM public.chat_rooms
  WHERE id = p_room_id
  FOR UPDATE;

  IF v_room_type IS NULL THEN
    RAISE EXCEPTION 'Ruang obrolan tidak ditemukan' USING ERRCODE = 'P0002';
  END IF;

  SELECT role INTO v_role
  FROM public.room_participants
  WHERE room_id = p_room_id
    AND profile_id = v_user_id
    AND deleted_at IS NULL;

  IF v_role IS NULL THEN
    RAISE EXCEPTION 'Anda bukan peserta aktif ruang obrolan ini' USING ERRCODE = '42501';
  END IF;

  IF v_room_type = 'group' THEN
    RAISE EXCEPTION 'Upgrade ruang grup ke Protokol v2 ditolak: pipeline pesan grup Protokol v2 belum diaktifkan'
      USING ERRCODE = '42501';
  END IF;

  IF v_current_ver >= 2 THEN
    RETURN jsonb_build_object(
      'success', true,
      'encryption_version', v_current_ver,
      'already_v2', true
    );
  END IF;

  -- Penegakan server F-13 + Blind Spot #3: seluruh peserta aktif WAJIB memiliki
  -- bundle v2 yang cocok dengan active_device_id & active_device_epoch serta
  -- user_devices.protocol_v2_active = TRUE (anti bundle basi/downgrade APK).
  SELECT COUNT(*)::INT INTO v_missing_count
  FROM public.room_participants rp
  WHERE rp.room_id = p_room_id
    AND rp.deleted_at IS NULL
    AND NOT EXISTS (
      SELECT 1
      FROM public.profiles p
      JOIN public.v2_identity_bundles b
        ON b.profile_id = p.id
      JOIN public.user_devices ud
        ON ud.profile_id = p.id
       AND ud.device_id = b.device_id
      WHERE p.id = rp.profile_id
        AND p.active_device_id IS NOT NULL
        AND b.device_id = p.active_device_id
        AND b.device_epoch = COALESCE(p.active_device_epoch, 1)
        AND ud.is_active = TRUE
        AND ud.protocol_v2_active = TRUE
    );

  IF v_missing_count > 0 THEN
    RAISE EXCEPTION 'Upgrade ke Protokol v2 ditolak: masih ada % peserta tanpa bundle v2 aktif',
      v_missing_count
      USING ERRCODE = '42501';
  END IF;

  UPDATE public.chat_rooms
  SET encryption_version = GREATEST(COALESCE(encryption_version, 0), 2)
  WHERE id = p_room_id;

  RETURN jsonb_build_object(
    'success', true,
    'encryption_version', 2,
    'already_v2', false
  );
END;
$$;

REVOKE ALL ON FUNCTION public.upgrade_room_encryption_v2(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.upgrade_room_encryption_v2(UUID) TO authenticated;

COMMIT;
