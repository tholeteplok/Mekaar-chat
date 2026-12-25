-- ==============================================================================
-- Migration: 188_harden_f4_bundle_access_and_chat_requests.sql
-- Description:
-- Menutup celah relasi sepihak (F-4) pada akses bundle kunci v2, kebijakan RLS
-- `chat_requests`, dan pembuatan ruang obrolan langsung:
-- 1. `public.can_access_v2_peer_bundle(p_caller_id, p_target_id)` (diff vs 172):
--    - Menolak pemanggilan langsung dengan pasangan arbitrer (`p_caller_id <> auth.uid()`).
--    - Memeriksa blokir dua arah paling dulu.
--    - Kontak hanya lolos bila KEDUA arah `user_contacts` ada (tanpa `OR` satu arah).
--    - `chat_requests` hanya lolos untuk `accepted` dua arah atau `pending` arah
--      target -> pemanggil (< 7 hari); `pending` pemanggil -> target tidak lolos.
--    - Target `chat_invitation_mode = 'everyone'` lolos (tetap tunduk blokir).
--    - Peserta aktif room tetap dipertahankan.
-- 2. Kebijakan RLS `public.chat_requests` (diff vs 58):
--    - INSERT: hanya `sender_id = auth.uid()`, `receiver_id <> sender_id`, `status = 'pending'`.
--    - UPDATE: hanya `receiver_id = auth.uid()`, dari `status = 'pending'` ke
--      `accepted`/`rejected`/`blocked`. Pengirim tidak dapat menyetujui permintaannya sendiri.
--    - RPC `accept_chat_request_bilateral` (migrasi 178) tetap menjadi jalur terima kanonis.
-- 3. `public.get_or_create_direct_room(other_user_id, requested_room_type, p_screenshot_protection)`
--    (diff vs 178):
--    - Baca `chat_invitation_mode` target dan tolak bila ada blokir dua arah.
--    - Room lama tetap dapat dibuka kembali oleh pesertanya (restore `deleted_at = NULL`).
--    - Pembuatan relasi/room baru wajib punya dasar sah (target `everyone`, kontak
--      bilateral, `chat_requests` `accepted`, atau khusus `guardian`: relasi guardian aktif).
--    - Penolakan tidak menyisipkan baris `user_contacts` maupun `room_participants`.
-- 4. Helper read-only `public.has_accepted_chat_relation(p_other_user_id)` untuk klien
--    (karena RLS `user_contacts` hanya mengekspos baris milik `auth.uid()`).
-- 5. Pre-flight deteksi duplikat pending + indeks unik parsial satu `pending` aktif
--    per pasangan `(sender_id, receiver_id) WHERE status = 'pending'`.
--    Migrasi berhenti bila ada data lama duplikat dan tidak menghapus baris diam-diam.
-- ==============================================================================

BEGIN;

-- ── 1. Helper F-4: can_access_v2_peer_bundle (diff dari migrasi 172) ────────
CREATE OR REPLACE FUNCTION public.can_access_v2_peer_bundle(
  p_caller_id UUID,
  p_target_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_caller_id IS NULL OR p_target_id IS NULL THEN
    RETURN FALSE;
  END IF;

  -- Tutup oracle pasangan arbitrer sebelum pengecekan apa pun termasuk self-check
  IF COALESCE(auth.role(), '') <> 'service_role'
     AND (auth.uid() IS NULL OR p_caller_id IS DISTINCT FROM auth.uid()) THEN
    RETURN FALSE;
  END IF;

  IF p_caller_id = p_target_id THEN
    RETURN TRUE;
  END IF;

  -- Blokir dua arah selalu diperiksa paling dulu dan menolak akses bundle
  IF EXISTS (
    SELECT 1 FROM public.user_blocks ub
    WHERE (ub.blocker_id = p_caller_id AND ub.blocked_id = p_target_id)
       OR (ub.blocker_id = p_target_id AND ub.blocked_id = p_caller_id)
  ) THEN
    RETURN FALSE;
  END IF;

  -- 1. Relasi kontak bilateral (kedua arah user_contacts wajib ada)
  IF EXISTS (
    SELECT 1
    FROM public.user_contacts uc_ab
    JOIN public.user_contacts uc_ba
      ON uc_ba.user_id = uc_ab.contact_user_id
     AND uc_ba.contact_user_id = uc_ab.user_id
    WHERE uc_ab.user_id = p_caller_id
      AND uc_ab.contact_user_id = p_target_id
  ) THEN
    RETURN TRUE;
  END IF;

  -- 2. Sesama peserta aktif pada minimal satu room (1:1, guardian, atau grup)
  IF EXISTS (
    SELECT 1
    FROM public.room_participants rp_a
    JOIN public.room_participants rp_b
      ON rp_b.room_id = rp_a.room_id
    WHERE rp_a.profile_id = p_caller_id
      AND rp_b.profile_id = p_target_id
      AND rp_a.deleted_at IS NULL
      AND rp_b.deleted_at IS NULL
  ) THEN
    RETURN TRUE;
  END IF;

  -- 3. Permintaan obrolan: hanya 'accepted' dua arah, atau 'pending' arah target -> pemanggil
  IF EXISTS (
    SELECT 1 FROM public.chat_requests cr
    WHERE (
      cr.status = 'accepted'
      AND (
        (cr.sender_id = p_caller_id AND cr.receiver_id = p_target_id)
        OR (cr.sender_id = p_target_id AND cr.receiver_id = p_caller_id)
      )
    )
    OR (
      cr.status = 'pending'
      AND cr.sender_id = p_target_id
      AND cr.receiver_id = p_caller_id
      AND cr.created_at > NOW() - INTERVAL '7 days'
    )
  ) THEN
    RETURN TRUE;
  END IF;

  -- 4. Target mode 'everyone' lolos (tetap tunduk pada blokir dua arah di atas)
  IF EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.id = p_target_id
      AND p.chat_invitation_mode = 'everyone'
  ) THEN
    RETURN TRUE;
  END IF;

  RETURN FALSE;
END;
$$;

REVOKE ALL ON FUNCTION public.can_access_v2_peer_bundle(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_access_v2_peer_bundle(UUID, UUID) TO authenticated;

-- ── 2. Kebijakan RLS public.chat_requests (diff dari migrasi 58) ────────────
DROP POLICY IF EXISTS chat_requests_insert_sender ON public.chat_requests;
CREATE POLICY chat_requests_insert_sender ON public.chat_requests
  FOR INSERT TO authenticated
  WITH CHECK (
    sender_id = auth.uid()
    AND receiver_id <> sender_id
    AND status = 'pending'
  );

DROP POLICY IF EXISTS chat_requests_update_receiver ON public.chat_requests;
CREATE POLICY chat_requests_update_receiver ON public.chat_requests
  FOR UPDATE TO authenticated
  USING (
    receiver_id = auth.uid()
    AND status = 'pending'
  )
  WITH CHECK (
    receiver_id = auth.uid()
    AND receiver_id <> sender_id
    AND status IN ('accepted', 'rejected', 'blocked')
  );

-- ── 3. get_or_create_direct_room (diff dari migrasi 178) ────────────────────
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

-- ── 4. Helper read-only has_accepted_chat_relation (untuk klien) ────────────
CREATE OR REPLACE FUNCTION public.has_accepted_chat_relation(p_other_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
BEGIN
  IF v_caller_id IS NULL OR p_other_user_id IS NULL OR v_caller_id = p_other_user_id THEN
    RETURN FALSE;
  END IF;

  -- 1. chat_requests berstatus 'accepted' dua arah
  IF EXISTS (
    SELECT 1 FROM public.chat_requests cr
    WHERE cr.status = 'accepted'
      AND (
        (cr.sender_id = v_caller_id AND cr.receiver_id = p_other_user_id)
        OR (cr.sender_id = p_other_user_id AND cr.receiver_id = v_caller_id)
      )
  ) THEN
    RETURN TRUE;
  END IF;

  -- 2. Kontak bilateral (kedua arah user_contacts ada)
  IF EXISTS (
    SELECT 1
    FROM public.user_contacts uc_ab
    JOIN public.user_contacts uc_ba
      ON uc_ba.user_id = uc_ab.contact_user_id
     AND uc_ba.contact_user_id = uc_ab.user_id
    WHERE uc_ab.user_id = v_caller_id
      AND uc_ab.contact_user_id = p_other_user_id
  ) THEN
    RETURN TRUE;
  END IF;

  -- 3. Room 'normal' bersama dengan kedua peserta aktif
  IF EXISTS (
    SELECT 1
    FROM public.room_participants rp_a
    JOIN public.room_participants rp_b
      ON rp_b.room_id = rp_a.room_id
    JOIN public.chat_rooms cr
      ON cr.id = rp_a.room_id
    WHERE cr.room_type = 'normal'
      AND rp_a.profile_id = v_caller_id
      AND rp_b.profile_id = p_other_user_id
      AND rp_a.deleted_at IS NULL
      AND rp_b.deleted_at IS NULL
  ) THEN
    RETURN TRUE;
  END IF;

  RETURN FALSE;
END;
$$;

REVOKE ALL ON FUNCTION public.has_accepted_chat_relation(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_accepted_chat_relation(UUID) TO authenticated;

-- ── 5. Pre-flight duplikat pending + indeks unik parsial ────────────────────
DO $$
DECLARE
  v_dup_pairs INT;
BEGIN
  SELECT COUNT(*) INTO v_dup_pairs
  FROM (
    SELECT sender_id, receiver_id
    FROM public.chat_requests
    WHERE status = 'pending'
    GROUP BY sender_id, receiver_id
    HAVING COUNT(*) > 1
  ) AS dup;

  IF v_dup_pairs > 0 THEN
    RAISE EXCEPTION
      'MIGRASI 188 DIHENTIKAN: ditemukan % pasangan (sender_id, receiver_id) dengan lebih dari satu baris chat_requests pending. Bersihkan manual terlebih dahulu; migrasi tidak menghapus baris diam-diam.',
      v_dup_pairs
      USING ERRCODE = '23505';
  END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS uq_chat_requests_active_pending_pair
  ON public.chat_requests (sender_id, receiver_id)
  WHERE status = 'pending';

COMMIT;
