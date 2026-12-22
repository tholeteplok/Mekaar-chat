-- ==============================================================================
-- Migration 174: Protokol v2 (Fase 2C) — Enkripsi Room v2, group_epoch &
-- (Direlokasi dari 168 agar berada sesudah migrasi 170–171 yang sudah live.)
--                Event Kontrol Append-Only
--
-- Keputusan terkunci D-8 A (anti-downgrade) & D-7 A (event append-only).
-- Mencakup:
-- 1. Kolom group_epoch pada public.chat_rooms.
-- 2. Kolom encryption_version & is_control_event pada public.messages
--    (menjaga CHECK constraint msg_type existing tetap utuh).
-- 3. Perluasan trigger enkripsi (enforce_room_encryption_v2) untuk grup v1+,
--    1:1/guardian/grup v2+, dan pencegahan downgrade encryption_version.
-- 4. RPC upgrade_room_encryption_v2(p_room_id UUID) & bump_group_epoch(p_room_id UUID).
-- ==============================================================================

BEGIN;

-- ── 1. Kolom group_epoch pada chat_rooms ───────────────────────────────────
ALTER TABLE public.chat_rooms
  ADD COLUMN IF NOT EXISTS group_epoch BIGINT NOT NULL DEFAULT 1;

-- ── 2. Kolom encryption_version & is_control_event pada messages ───────────
ALTER TABLE public.messages
  ADD COLUMN IF NOT EXISTS encryption_version SMALLINT NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS is_control_event BOOLEAN NOT NULL DEFAULT FALSE;

CREATE INDEX IF NOT EXISTS idx_messages_room_non_control_created
  ON public.messages (room_id, created_at DESC)
  WHERE is_deleted = FALSE
    AND is_silent_deleted = FALSE
    AND is_control_event = FALSE;

-- ── 3. Trigger anti-plaintext & anti-downgrade v2 ──────────────────────────
CREATE OR REPLACE FUNCTION public.enforce_room_encryption_v2()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_room_type TEXT;
  v_room_enc_ver INT;
BEGIN
  -- Lewati tombstone penghapusan dan pesan sistem internal plaintext
  IF COALESCE(NEW.is_deleted, FALSE) = TRUE THEN
    RETURN NEW;
  END IF;

  IF COALESCE(NEW.msg_type, 'text') = 'system'
     AND COALESCE(NEW.is_encrypted, FALSE) = FALSE THEN
    RETURN NEW;
  END IF;

  SELECT cr.room_type, COALESCE(cr.encryption_version, 0)
  INTO v_room_type, v_room_enc_ver
  FROM public.chat_rooms AS cr
  WHERE cr.id = NEW.room_id;

  IF v_room_type IS NULL THEN
    RETURN NEW;
  END IF;

  -- Grup v1+: tolak pesan tidak terenkripsi
  IF v_room_type = 'group' AND v_room_enc_ver >= 1 THEN
    IF COALESCE(NEW.is_encrypted, FALSE) = FALSE THEN
      RAISE EXCEPTION 'Pesan tidak terenkripsi ditolak pada grup E2EE (v1+).'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  -- Room v2+ (1:1, guardian, maupun grup): tolak plaintext & cegah downgrade (D-8 A)
  IF v_room_enc_ver >= 2 THEN
    IF COALESCE(NEW.is_encrypted, FALSE) = FALSE THEN
      RAISE EXCEPTION 'Pesan tidak terenkripsi ditolak pada room Protokol v2.'
        USING ERRCODE = '42501';
    END IF;

    IF COALESCE(NEW.encryption_version, 0) < v_room_enc_ver THEN
      RAISE EXCEPTION 'Downgrade encryption_version ditolak (% < %).',
        COALESCE(NEW.encryption_version, 0), v_room_enc_ver
        USING ERRCODE = '42501';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.enforce_room_encryption_v2() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_enforce_group_v1_encryption ON public.messages;
DROP TRIGGER IF EXISTS trg_enforce_room_encryption_v2 ON public.messages;
CREATE TRIGGER trg_enforce_room_encryption_v2
  BEFORE INSERT ON public.messages
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_room_encryption_v2();

-- ── 4. RPC upgrade_room_encryption_v2 ──────────────────────────────────────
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

  IF v_room_type = 'group' AND v_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Hanya Admin atau Pemilik grup yang dapat meningkatkan grup ke Protokol v2'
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
  SET encryption_version = GREATEST(COALESCE(encryption_version, 0), 2),
      updated_at = NOW()
  WHERE id = p_room_id;

  RETURN jsonb_build_object(
    'success', true,
    'encryption_version', 2,
    'already_v2', false
  );
END;
$$;

REVOKE ALL ON FUNCTION public.upgrade_room_encryption_v2(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.upgrade_room_encryption_v2(UUID) TO authenticated;

-- ── 5. RPC bump_group_epoch ────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.bump_group_epoch(p_room_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_room_type TEXT;
  v_new_epoch BIGINT;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Tidak terotentikasi' USING ERRCODE = '42501';
  END IF;

  SELECT room_type INTO v_room_type
  FROM public.chat_rooms
  WHERE id = p_room_id
  FOR UPDATE;

  IF v_room_type IS NULL THEN
    RAISE EXCEPTION 'Ruang obrolan tidak ditemukan' USING ERRCODE = 'P0002';
  END IF;

  IF v_room_type <> 'group' THEN
    RAISE EXCEPTION 'bump_group_epoch hanya berlaku untuk ruang grup' USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.room_participants
    WHERE room_id = p_room_id
      AND profile_id = v_user_id
      AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Anda bukan peserta aktif grup ini' USING ERRCODE = '42501';
  END IF;

  UPDATE public.chat_rooms
  SET group_epoch = COALESCE(group_epoch, 1) + 1,
      updated_at = NOW()
  WHERE id = p_room_id
  RETURNING group_epoch INTO v_new_epoch;

  RETURN jsonb_build_object(
    'success', true,
    'group_epoch', v_new_epoch
  );
END;
$$;

REVOKE ALL ON FUNCTION public.bump_group_epoch(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.bump_group_epoch(UUID) TO authenticated;

COMMIT;
