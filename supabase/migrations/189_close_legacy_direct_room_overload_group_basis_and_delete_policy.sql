-- ==============================================================================
-- Migration: 189_close_legacy_direct_room_overload_group_basis_and_delete_policy.sql
--
-- Perbaikan F-4 susulan — tutup jalur lama pasca migrasi 188:
-- 1. Overload lama `public.get_or_create_direct_room(UUID, TEXT)` (migrasi 05):
--    `REVOKE EXECUTE` dari `PUBLIC`, `anon`, dan `authenticated`.
--    Badan fungsi lama tidak diubah dan tidak diarahkan ke overload 3 argumen.
-- 2. `public.get_or_create_direct_room(UUID, TEXT, BOOLEAN)` (diff dari 188):
--    Tambahkan tepat satu dasar sah pada gerbang pembuatan room baru untuk
--    `requested_room_type = 'normal'`: sesama peserta aktif grup
--    (`chat_rooms.room_type = 'group'`, kedua baris `room_participants.deleted_at IS NULL`,
--    dikunci `FOR SHARE OF rp_a, rp_b` sebelum INSERT room).
--    Seluruh gerbang, kode error, urutan, dan perilaku lain dari migrasi 188 dipertahankan persis.
-- 3. Kebijakan RLS DELETE `public.chat_requests`:
--    Hanya pengirim (`sender_id = auth.uid()`) dan hanya baris `status = 'pending'`,
--    agar `cancelOutgoingRequest` di klien bekerja tanpa membuka penghapusan ke
--    penerima, pihak ketiga, atau baris non-pending.
-- ==============================================================================

-- ── 1. Tutup overload lama 2 argumen (migrasi 05) ────────────────────────────
REVOKE EXECUTE ON FUNCTION public.get_or_create_direct_room(UUID, TEXT)
  FROM PUBLIC, anon, authenticated;

-- ── 2. get_or_create_direct_room 3 argumen (diff dari migrasi 188) ───────────
CREATE OR REPLACE FUNCTION public.get_or_create_direct_room(
  other_user_id UUID,
  requested_room_type TEXT DEFAULT 'normal',
  p_screenshot_protection BOOLEAN DEFAULT TRUE
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  v_target_mode TEXT;
  v_has_valid_basis BOOLEAN := FALSE;
  existing_room_id UUID;
  new_room_id UUID;
BEGIN
  IF current_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  IF other_user_id IS NULL THEN
    RAISE EXCEPTION 'Other user is required';
  END IF;

  IF current_user_id = other_user_id THEN
    RAISE EXCEPTION 'Cannot create direct room with yourself';
  END IF;

  IF requested_room_type NOT IN ('normal', 'guardian') THEN
    RAISE EXCEPTION 'Unsupported room type: %', requested_room_type;
  END IF;

  -- Baca mode undangan target dan pastikan profil target ada
  SELECT COALESCE(p.chat_invitation_mode, 'approved_only')
  INTO v_target_mode
  FROM public.profiles p
  WHERE p.id = other_user_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Target user not found' USING ERRCODE = 'P0002';
  END IF;

  -- Blokir dua arah selalu menolak pembukaan maupun pembuatan ruang baru
  IF EXISTS (
    SELECT 1 FROM public.user_blocks ub
    WHERE (ub.blocker_id = current_user_id AND ub.blocked_id = other_user_id)
       OR (ub.blocker_id = other_user_id AND ub.blocked_id = current_user_id)
  ) THEN
    RAISE EXCEPTION 'Tidak diizinkan membuat atau membuka ruang obrolan dengan pengguna terblokir'
      USING ERRCODE = '42501';
  END IF;

  -- Room lama tetap dapat dibuka pesertanya tanpa memicu gerbang relasi baru
  SELECT rp1.room_id
  INTO existing_room_id
  FROM public.room_participants AS rp1
  JOIN public.room_participants AS rp2
    ON rp2.room_id = rp1.room_id
  JOIN public.chat_rooms AS cr
    ON cr.id = rp1.room_id
  WHERE rp1.profile_id = current_user_id
    AND rp2.profile_id = other_user_id
    AND cr.room_type = requested_room_type
  LIMIT 1;

  IF existing_room_id IS NOT NULL THEN
    -- Restore: ONLY clear deleted_at. NEVER clear history_cleared_at!
    UPDATE public.room_participants
    SET deleted_at = NULL
    WHERE room_id = existing_room_id
      AND profile_id = current_user_id;

    RETURN existing_room_id;
  END IF;

  -- Gerbang dasar sah untuk pembuatan room baru (sebelum INSERT apa pun)
  IF v_target_mode = 'everyone' THEN
    v_has_valid_basis := TRUE;
  ELSIF EXISTS (
    SELECT 1
    FROM public.user_contacts uc_ab
    JOIN public.user_contacts uc_ba
      ON uc_ba.user_id = uc_ab.contact_user_id
     AND uc_ba.contact_user_id = uc_ab.user_id
    WHERE uc_ab.user_id = current_user_id
      AND uc_ab.contact_user_id = other_user_id
  ) THEN
    v_has_valid_basis := TRUE;
  ELSIF EXISTS (
    SELECT 1 FROM public.chat_requests cr
    WHERE cr.status = 'accepted'
      AND (
        (cr.sender_id = current_user_id AND cr.receiver_id = other_user_id)
        OR (cr.sender_id = other_user_id AND cr.receiver_id = current_user_id)
      )
  ) THEN
    v_has_valid_basis := TRUE;
  ELSIF requested_room_type = 'guardian' AND EXISTS (
    SELECT 1 FROM public.guardians g
    WHERE g.status = 'active'
      AND (
        (g.owner_id = current_user_id AND g.guardian_id = other_user_id)
        OR (g.owner_id = other_user_id AND g.guardian_id = current_user_id)
      )
  ) THEN
    v_has_valid_basis := TRUE;
  ELSIF requested_room_type = 'normal' THEN
    -- Sesama peserta aktif grup (kanal SKDM): kunci baris peserta secara FOR SHARE
    -- agar pengeluaran/keluar anggota yang konkuren terserialisasi sebelum INSERT room.
    PERFORM 1
    FROM public.room_participants rp_a
    JOIN public.room_participants rp_b
      ON rp_b.room_id = rp_a.room_id
    JOIN public.chat_rooms grp
      ON grp.id = rp_a.room_id
    WHERE rp_a.profile_id = current_user_id
      AND rp_b.profile_id = other_user_id
      AND rp_a.deleted_at IS NULL
      AND rp_b.deleted_at IS NULL
      AND grp.room_type = 'group'
    ORDER BY rp_a.room_id
    LIMIT 1
    FOR SHARE OF rp_a, rp_b;

    IF FOUND THEN
      v_has_valid_basis := TRUE;
    END IF;
  END IF;

  IF NOT v_has_valid_basis THEN
    RAISE EXCEPTION 'Tidak diizinkan membuat ruang obrolan langsung tanpa persetujuan penerima atau relasi sah'
      USING ERRCODE = '42501';
  END IF;

  INSERT INTO public.chat_rooms (room_type)
  VALUES (requested_room_type)
  RETURNING id INTO new_room_id;

  INSERT INTO public.room_participants (room_id, profile_id, screenshot_protection_enabled)
  VALUES
    (new_room_id, current_user_id, p_screenshot_protection),
    (new_room_id, other_user_id, p_screenshot_protection);

  -- Daftarkan kontak setelah gerbang lolos:
  -- normal -> bilateral; guardian -> inisiator saja (pertahankan perilaku 178).
  IF requested_room_type = 'normal' THEN
    INSERT INTO public.user_contacts (user_id, contact_user_id, updated_at)
    VALUES
      (current_user_id, other_user_id, NOW()),
      (other_user_id, current_user_id, NOW())
    ON CONFLICT (user_id, contact_user_id) DO NOTHING;
  ELSE
    INSERT INTO public.user_contacts (user_id, contact_user_id)
    VALUES (current_user_id, other_user_id)
    ON CONFLICT (user_id, contact_user_id) DO NOTHING;
  END IF;

  RETURN new_room_id;
END;
$$;

REVOKE ALL ON FUNCTION public.get_or_create_direct_room(UUID, TEXT, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_or_create_direct_room(UUID, TEXT, BOOLEAN) TO authenticated;

-- ── 3. Kebijakan RLS DELETE public.chat_requests (sender-only pending) ───────
GRANT DELETE ON TABLE public.chat_requests TO authenticated;

DROP POLICY IF EXISTS chat_requests_delete_sender_pending ON public.chat_requests;
CREATE POLICY chat_requests_delete_sender_pending ON public.chat_requests
  FOR DELETE TO authenticated
  USING (
    sender_id = auth.uid()
    AND status = 'pending'
  );
