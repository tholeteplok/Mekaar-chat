-- ============================================================================
-- Migration 162: Transactional Session Reset Room Marker RPC
-- ============================================================================
-- Tujuan:
--   Menjadikan penandaan reset sesi per room satu transaksi atomik di server
--   (history_cleared_at + hidden_messages + hidden_calls) dengan stempel
--   waktu server (`clock_timestamp()`), serta memindahkan pemeriksaan legal hold
--   (diri sendiri maupun peserta lain) ke server sehingga klien tidak perlu
--   membaca `profiles.legal_hold_active` peserta lain dan tidak membocorkan
--   identitas peserta yang sedang ber-hold.
--
-- Keamanan:
--   - `_is_room_under_legal_hold(UUID)`: REVOKE ALL FROM PUBLIC, anon, authenticated;
--     GRANT EXECUTE TO service_role saja (dipanggil internal oleh SECURITY DEFINER).
--   - `mark_room_history_cleared_for_reset(UUID)`: pola DR-01 (`auth.uid()` wajib
--     ada dan wajib peserta `room_participants`), REVOKE ALL FROM PUBLIC, anon,
--     GRANT EXECUTE TO authenticated.
--   - Kedua fungsi adalah definisi baru (tidak mengubah fungsi yang sudah ada).
-- ============================================================================

CREATE OR REPLACE FUNCTION public._is_room_under_legal_hold(p_room_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.room_participants rp
    JOIN public.profiles p ON p.id = rp.profile_id
    WHERE rp.room_id = p_room_id
      AND COALESCE(p.legal_hold_active, FALSE) = TRUE
  );
$$;

REVOKE ALL ON FUNCTION public._is_room_under_legal_hold(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._is_room_under_legal_hold(UUID) TO service_role;

CREATE OR REPLACE FUNCTION public.mark_room_history_cleared_for_reset(p_room_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_now TIMESTAMPTZ;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.room_participants
    WHERE room_id = p_room_id
      AND profile_id = v_user_id
  ) THEN
    RAISE EXCEPTION 'Not a participant of this room';
  END IF;

  IF public._is_room_under_legal_hold(p_room_id) THEN
    RETURN jsonb_build_object(
      'status', 'held',
      'cleared_at', NULL
    );
  END IF;

  v_now := clock_timestamp();

  UPDATE public.room_participants
  SET history_cleared_at = GREATEST(
    COALESCE(history_cleared_at, '-infinity'::timestamptz),
    v_now
  )
  WHERE room_id = p_room_id
    AND profile_id = v_user_id;

  INSERT INTO public.hidden_messages (profile_id, message_id)
  SELECT v_user_id, m.id
  FROM public.messages m
  WHERE m.room_id = p_room_id
    AND m.created_at <= v_now
  ON CONFLICT (profile_id, message_id) DO NOTHING;

  INSERT INTO public.hidden_calls (profile_id, call_id)
  SELECT v_user_id, c.id
  FROM public.calls c
  WHERE c.room_id = p_room_id
    AND c.created_at <= v_now
  ON CONFLICT (profile_id, call_id) DO NOTHING;

  RETURN jsonb_build_object(
    'status', 'cleared',
    'cleared_at', v_now
  );
END;
$$;

REVOKE ALL ON FUNCTION public.mark_room_history_cleared_for_reset(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mark_room_history_cleared_for_reset(UUID) TO authenticated;
