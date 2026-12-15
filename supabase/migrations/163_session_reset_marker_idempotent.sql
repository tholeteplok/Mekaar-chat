-- ============================================================================
-- Migration 163: Idempotent Transactional Session Reset Room Marker RPC
-- ============================================================================
-- Tujuan:
--   1. Menghapus signatur lama `mark_room_history_cleared_for_reset(UUID)` dan
--      fungsi pembantu `_is_room_under_legal_hold(UUID)` agar tidak tertinggal
--      sebagai overload yang bisa dipanggil tanpa `p_reset_started_at`.
--   2. Mendefinisikan `mark_room_history_cleared_for_reset(uuid, timestamptz)`
--      secara mandiri (aman baik bila 162 sudah diterapkan maupun belum):
--      - `SET search_path = public, pg_temp`
--      - Validasi `p_reset_started_at IS NOT NULL` & kepemilikan `room_participants`
--      - Mengunci baris `profiles` peserta room (`ORDER BY id ASC FOR SHARE`)
--        sebelum memeriksa `legal_hold_active` agar terserialisasi terhadap
--        `admin_set_legal_hold` (`FOR UPDATE`, migrasi 152)
--      - Mengunci baris peserta pemanggil (`FOR UPDATE`) & menjaga idempotensi:
--        bila `history_cleared_at >= p_reset_started_at`, mengembalikan penanda
--        yang ada tanpa menulis apa pun sehingga pesan pasca-penanda pertama
--        tidak ikut ter-hide pada ulangan operasi reset yang sama
--      - `REVOKE ALL ... FROM PUBLIC, anon, authenticated;` lalu
--        `GRANT EXECUTE ... TO authenticated, service_role;`
--   - Tidak mengubah `hide_all_room_messages` maupun `hide_all_room_calls`.
-- ============================================================================

DROP FUNCTION IF EXISTS public.mark_room_history_cleared_for_reset(UUID);
DROP FUNCTION IF EXISTS public._is_room_under_legal_hold(UUID);

CREATE OR REPLACE FUNCTION public.mark_room_history_cleared_for_reset(
  p_room_id UUID,
  p_reset_started_at TIMESTAMPTZ
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_is_held BOOLEAN := FALSE;
  v_existing_cleared_at TIMESTAMPTZ;
  v_now TIMESTAMPTZ;
BEGIN
  -- 1. Validasi p_reset_started_at wajib ada
  IF p_reset_started_at IS NULL THEN
    RAISE EXCEPTION 'p_reset_started_at is required';
  END IF;

  -- 2. Validasi autentikasi & keanggotaan room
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

  -- 3. Kunci baris profiles peserta room ORDER BY id ASC FOR SHARE, lalu periksa hold
  PERFORM 1
  FROM public.profiles p
  JOIN public.room_participants rp ON rp.profile_id = p.id
  WHERE rp.room_id = p_room_id
  ORDER BY p.id ASC
  FOR SHARE OF p;

  SELECT EXISTS (
    SELECT 1
    FROM public.profiles p
    JOIN public.room_participants rp ON rp.profile_id = p.id
    WHERE rp.room_id = p_room_id
      AND COALESCE(p.legal_hold_active, FALSE) = TRUE
  ) INTO v_is_held;

  IF v_is_held THEN
    RETURN jsonb_build_object(
      'status', 'held',
      'cleared_at', NULL
    );
  END IF;

  -- 4. Kunci baris peserta pemanggil FOR UPDATE & periksa idempotensi operasi sama
  SELECT history_cleared_at
  INTO v_existing_cleared_at
  FROM public.room_participants
  WHERE room_id = p_room_id
    AND profile_id = v_user_id
  FOR UPDATE;

  IF v_existing_cleared_at IS NOT NULL
     AND v_existing_cleared_at >= p_reset_started_at THEN
    RETURN jsonb_build_object(
      'status', 'cleared',
      'cleared_at', v_existing_cleared_at
    );
  END IF;

  -- 5. Tulis penanda baru dengan waktu server monotonik & hide isi <= v_now
  v_now := GREATEST(
    clock_timestamp(),
    COALESCE(v_existing_cleared_at, '-infinity'::timestamptz)
  );

  UPDATE public.room_participants
  SET history_cleared_at = v_now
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

REVOKE ALL ON FUNCTION public.mark_room_history_cleared_for_reset(UUID, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_room_history_cleared_for_reset(UUID, TIMESTAMPTZ) TO authenticated, service_role;
