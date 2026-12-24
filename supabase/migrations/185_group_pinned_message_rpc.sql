-- 185_group_pinned_message_rpc.sql
-- Pesan Disematkan Grup (Opsi A — E2EE Murni, 1 pesan aktif per grup, owner & admin only)

ALTER TABLE public.chat_rooms
  ADD COLUMN IF NOT EXISTS pinned_message_id UUID REFERENCES public.messages(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS pinned_message_created_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS pinned_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS pinned_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL;

CREATE OR REPLACE FUNCTION public.pin_group_message(
  p_room_id UUID,
  p_message_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_caller_id UUID;
  v_room_type TEXT;
  v_role TEXT;
  v_history_cleared_at TIMESTAMPTZ;
  v_msg_created_at TIMESTAMPTZ;
  v_msg_type TEXT;
  v_is_deleted BOOLEAN;
  v_is_silent_deleted BOOLEAN;
  v_is_view_once BOOLEAN;
  v_content TEXT;
  v_pinned_at TIMESTAMPTZ;
BEGIN
  v_caller_id := auth.uid();
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Autentikasi diperlukan untuk menyematkan pesan.'
      USING ERRCODE = '42501';
  END IF;

  SELECT room_type
    INTO v_room_type
  FROM public.chat_rooms
  WHERE id = p_room_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Ruang obrolan tidak ditemukan.'
      USING ERRCODE = 'P0002';
  END IF;

  IF v_room_type <> 'group' THEN
    RAISE EXCEPTION 'Fitur sematkan pesan hanya tersedia untuk obrolan grup.'
      USING ERRCODE = '42501';
  END IF;

  SELECT role, history_cleared_at
    INTO v_role, v_history_cleared_at
  FROM public.room_participants
  WHERE room_id = p_room_id
    AND profile_id = v_caller_id
    AND deleted_at IS NULL;

  IF NOT FOUND OR v_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Akses ditolak: Hanya pemilik atau admin grup yang dapat menyematkan pesan.'
      USING ERRCODE = '42501';
  END IF;

  -- Lepas sematan
  IF p_message_id IS NULL THEN
    UPDATE public.chat_rooms
    SET pinned_message_id = NULL,
        pinned_message_created_at = NULL,
        pinned_at = NULL,
        pinned_by = NULL,
        updated_at = NOW()
    WHERE id = p_room_id;

    RETURN jsonb_build_object(
      'pinned_message_id', NULL,
      'pinned_message_created_at', NULL,
      'pinned_at', NULL,
      'pinned_by', NULL
    );
  END IF;

  -- Validasi pesan target harus berasal dari grup yang sama
  SELECT created_at, msg_type, is_deleted, is_silent_deleted, is_view_once, content
    INTO v_msg_created_at, v_msg_type, v_is_deleted, v_is_silent_deleted, v_is_view_once, v_content
  FROM public.messages
  WHERE id = p_message_id
    AND room_id = p_room_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pesan tidak ditemukan di grup ini.'
      USING ERRCODE = 'P0002';
  END IF;

  IF COALESCE(v_is_deleted, FALSE) = TRUE
     OR COALESCE(v_is_silent_deleted, FALSE) = TRUE
     OR v_msg_type = 'system'
     OR COALESCE(v_is_view_once, FALSE) = TRUE THEN
    RAISE EXCEPTION 'Pesan ini tidak dapat disematkan.'
      USING ERRCODE = '22023';
  END IF;

  IF v_content IS NOT NULL AND (
       v_content LIKE '__MEKAAR_E2EE_%'
       OR v_content LIKE '{"type":"sender_key%'
       OR v_content LIKE '{"type":"skdm%'
     ) THEN
    RAISE EXCEPTION 'Pesan kontrol atau sentinel E2EE tidak dapat disematkan.'
      USING ERRCODE = '22023';
  END IF;

  IF v_history_cleared_at IS NOT NULL AND v_msg_created_at <= v_history_cleared_at THEN
    RAISE EXCEPTION 'Pesan sebelum batas riwayat Anda tidak dapat disematkan.'
      USING ERRCODE = '42501';
  END IF;

  v_pinned_at := NOW();

  UPDATE public.chat_rooms
  SET pinned_message_id = p_message_id,
      pinned_message_created_at = v_msg_created_at,
      pinned_at = v_pinned_at,
      pinned_by = v_caller_id,
      updated_at = NOW()
  WHERE id = p_room_id;

  RETURN jsonb_build_object(
    'pinned_message_id', p_message_id,
    'pinned_message_created_at', v_msg_created_at,
    'pinned_at', v_pinned_at,
    'pinned_by', v_caller_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.pin_group_message(UUID, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pin_group_message(UUID, UUID) TO authenticated;

CREATE OR REPLACE FUNCTION public.clear_pinned_message_on_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE public.chat_rooms
  SET pinned_message_id = NULL,
      pinned_message_created_at = NULL,
      pinned_at = NULL,
      pinned_by = NULL,
      updated_at = NOW()
  WHERE pinned_message_id = NEW.id;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_clear_pinned_message_on_delete ON public.messages;
CREATE TRIGGER trg_clear_pinned_message_on_delete
  AFTER UPDATE OF is_deleted, is_silent_deleted ON public.messages
  FOR EACH ROW
  WHEN (NEW.is_deleted = TRUE OR NEW.is_silent_deleted = TRUE)
  EXECUTE FUNCTION public.clear_pinned_message_on_delete();
