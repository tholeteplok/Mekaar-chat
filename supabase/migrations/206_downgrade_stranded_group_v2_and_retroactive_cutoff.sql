-- ============================================================================
-- Migration 206: Downgrade Grup Terdampar v2 + RPC Cutoff Retroaktif Aman
-- ============================================================================
-- Tujuan:
--   1. R4 / C12 (Adendum 2): Menurunkan `chat_rooms.encryption_version` dari >=2
--      ke 1 untuk ruang grup (`room_type = 'group'`) yang terdampar TANPA pesan
--      `encryption_version >= 2`. Mengunci baris sasaran `FOR UPDATE` lalu
--      memeriksa ulang ketiadaan pesan v2 sesudah kunci agar INSERT v2 konkuren
--      tidak lolos di antara cek dan UPDATE. Tidak menyentuh `updated_at`
--      (kolom tersebut tidak ada pada `public.chat_rooms`).
--   2. R10 / C27 (Adendum 1): Menyediakan RPC idempoten
--      `mark_room_history_cleared_at_cutoff(p_room_id, p_cutoff_at)` untuk
--      pembersihan retroaktif perangkat kotor lama berbasis cutoff waktu terbit
--      identitas yang sudah terbukti, TANPA menyembunyikan pesan baru pasca-cutoff
--      dan tetap menghormati `legal_hold_active` (serialisasi `FOR SHARE` persis
--      pola migrasi 163).
-- ============================================================================

DO $$
DECLARE
  rec RECORD;
  v_has_v2_message BOOLEAN;
BEGIN
  FOR rec IN
    SELECT id
    FROM public.chat_rooms
    WHERE room_type = 'group'
      AND COALESCE(encryption_version, 0) >= 2
    ORDER BY id ASC
    FOR UPDATE
  LOOP
    SELECT EXISTS (
      SELECT 1
      FROM public.messages m
      WHERE m.room_id = rec.id
        AND COALESCE(m.encryption_version, 0) >= 2
    ) INTO v_has_v2_message;

    IF NOT v_has_v2_message THEN
      UPDATE public.chat_rooms
      SET encryption_version = 1
      WHERE id = rec.id
        AND room_type = 'group'
        AND COALESCE(encryption_version, 0) >= 2;
    END IF;
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.mark_room_history_cleared_at_cutoff(
  p_room_id UUID,
  p_cutoff_at TIMESTAMPTZ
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
  v_clamped_cutoff TIMESTAMPTZ;
  v_effective_cutoff TIMESTAMPTZ;
BEGIN
  -- 1. Validasi parameter cutoff wajib ada
  IF p_cutoff_at IS NULL THEN
    RAISE EXCEPTION 'p_cutoff_at is required';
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

  -- 3. Kunci baris profiles peserta room ORDER BY id ASC FOR SHARE, lalu cek hold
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

  -- 4. Kunci baris peserta pemanggil FOR UPDATE, lalu ULANGI cek peserta
  -- sesudah kunci: peserta yang terhapus konkuren di antara cek awal dan
  -- kunci tidak boleh lolos (baris absen sesudah lock = bukan peserta).
  SELECT history_cleared_at
  INTO v_existing_cleared_at
  FROM public.room_participants
  WHERE room_id = p_room_id
    AND profile_id = v_user_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Not a participant of this room';
  END IF;

  v_clamped_cutoff := LEAST(p_cutoff_at, clock_timestamp());

  IF v_existing_cleared_at IS NOT NULL
     AND v_existing_cleared_at >= v_clamped_cutoff THEN
    -- Early-return tetap menyembunyikan pesan/panggilan <= penanda yang ada:
    -- penanda bisa terpasang jalur lain tanpa hide, atau pesan backdated
    -- tiba sesudah penanda. Idempoten lewat ON CONFLICT DO NOTHING.
    INSERT INTO public.hidden_messages (profile_id, message_id)
    SELECT v_user_id, m.id
    FROM public.messages m
    WHERE m.room_id = p_room_id
      AND m.created_at <= v_existing_cleared_at
    ON CONFLICT (profile_id, message_id) DO NOTHING;

    INSERT INTO public.hidden_calls (profile_id, call_id)
    SELECT v_user_id, c.id
    FROM public.calls c
    WHERE c.room_id = p_room_id
      AND c.created_at <= v_existing_cleared_at
    ON CONFLICT (profile_id, call_id) DO NOTHING;

    RETURN jsonb_build_object(
      'status', 'cleared',
      'cleared_at', v_existing_cleared_at
    );
  END IF;

  v_effective_cutoff := GREATEST(
    COALESCE(v_existing_cleared_at, '-infinity'::timestamptz),
    v_clamped_cutoff
  );

  UPDATE public.room_participants
  SET history_cleared_at = v_effective_cutoff
  WHERE room_id = p_room_id
    AND profile_id = v_user_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Not a participant of this room';
  END IF;

  -- 5. Sembunyikan HANYA pesan dan panggilan <= cutoff efektif
  INSERT INTO public.hidden_messages (profile_id, message_id)
  SELECT v_user_id, m.id
  FROM public.messages m
  WHERE m.room_id = p_room_id
    AND m.created_at <= v_effective_cutoff
  ON CONFLICT (profile_id, message_id) DO NOTHING;

  INSERT INTO public.hidden_calls (profile_id, call_id)
  SELECT v_user_id, c.id
  FROM public.calls c
  WHERE c.room_id = p_room_id
    AND c.created_at <= v_effective_cutoff
  ON CONFLICT (profile_id, call_id) DO NOTHING;

  RETURN jsonb_build_object(
    'status', 'cleared',
    'cleared_at', v_effective_cutoff
  );
END;
$$;

REVOKE ALL ON FUNCTION public.mark_room_history_cleared_at_cutoff(UUID, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_room_history_cleared_at_cutoff(UUID, TIMESTAMPTZ) TO authenticated, service_role;
