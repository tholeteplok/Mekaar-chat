-- ==============================================================================
-- Migration: 194_delete_contact_explicit_history_guardian_guard_and_skdm_no_contact.sql
--
-- Opsi 2 + Perbaikan SKDM:
-- 1. `public.delete_contact_and_chat(p_contact_user_id UUID, p_history_mode TEXT DEFAULT 'self_only')`
--    - Menghapus definisi lama 1 argumen (return BOOLEAN) agar tidak bentrok
--      tipe kembalian dan tidak menimbulkan overload ambigu.
--    - Menghapus relasi `user_contacts` kedua arah dan `chat_requests` kedua arah
--      dalam satu transaksi atomik; `guardians`, `user_blocks`, kontak pihak ketiga,
--      dan ruang grup bersama tidak diubah.
--    - Pilihan riwayat privat (`p_history_mode`):
--      * `'self_only'` (default): memutus kontak/undangan + soft-hide room privat
--        sasaran bagi pemanggil saja (salinan lawan tetap utuh).
--      * `'both_sides'` (opt-in): memutus kontak/undangan + best-effort hapus
--        objek storage `chat-media` + hard-delete room privat sasaran.
--      * Nilai selain `'self_only'` dan `'both_sides'` ditolak `22023` tanpa mutasi.
--    - Pengecualian Guardian aktif: selama terdapat baris `public.guardians`
--      dengan `status = 'active'` antara pemanggil dan kontak, room bilateral
--      bertipe `'guardian'` tidak disembunyikan/dihapus pada mode mana pun dan
--      dikembalikan melalui `preserved_guardian_room_ids`.
--    - Legal Hold hanya melindungi room bukti: baris `public.profiles` kedua
--      pihak dikunci `ORDER BY id ASC FOR SHARE` sebelum membaca
--      `legal_hold_active` (terserialisasi terhadap `admin_set_legal_hold`).
--      Relasi `user_contacts` dan `chat_requests` kedua arah tetap terhapus
--      dalam transaksi yang sama, sementara seluruh room bilateral sasaran
--      dilewati (tidak disembunyikan/dihapus pada mode mana pun) dan
--      dikembalikan melalui `preserved_legal_hold_room_ids` (room guardian
--      aktif tetap hanya di `preserved_guardian_room_ids`, tidak dobel).
--    - Kembalian JSONB: `deleted`, `history_mode`, `deleted_room_ids`,
--      `cleared_room_ids`, `preserved_guardian_room_ids`,
--      `preserved_legal_hold_room_ids`.
--    - Hak akses: `REVOKE ALL ... FROM PUBLIC, anon`; `GRANT EXECUTE ... TO authenticated`.
--
-- 2. `public.get_or_create_direct_room(UUID, TEXT, BOOLEAN)` (diff dari 189):
--    - Bila pembuatan room `'normal'` lolos HANYA karena dasar sesama peserta
--      aktif grup (`v_group_basis_only = TRUE`, jalur SKDM), room tetap dibuat
--      tetapi TIDAK menambahkan baris ke `public.user_contacts`.
--    - Seluruh gerbang, urutan, kunci `FOR SHARE OF rp_a, rp_b`, dan kode error
--      dari migrasi 189 dipertahankan.
-- ==============================================================================

BEGIN;

-- ── 1. Hapus definisi lama 1 argumen (return BOOLEAN) ────────────────────────
DROP FUNCTION IF EXISTS public.delete_contact_and_chat(UUID);

-- ── 2. Tulis ulang public.delete_contact_and_chat (JSONB + history mode) ─────
CREATE OR REPLACE FUNCTION public.delete_contact_and_chat(
  p_contact_user_id UUID,
  p_history_mode TEXT DEFAULT 'self_only'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, storage, pg_temp
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
  v_history_mode TEXT;
  v_locked_contacts INT := 0;
  v_has_active_guardian BOOLEAN := FALSE;
  v_is_legal_hold BOOLEAN := FALSE;
  v_now TIMESTAMPTZ := clock_timestamp();
  v_room_rec RECORD;
  v_room_id UUID;
  v_target_room_ids UUID[] := ARRAY[]::UUID[];
  v_preserved_guardian_room_ids UUID[] := ARRAY[]::UUID[];
  v_preserved_legal_hold_room_ids UUID[] := ARRAY[]::UUID[];
  v_deleted_room_ids UUID[] := ARRAY[]::UUID[];
  v_cleared_room_ids UUID[] := ARRAY[]::UUID[];
BEGIN
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

  IF p_contact_user_id IS NULL OR p_contact_user_id = v_caller_id THEN
    RAISE EXCEPTION 'Target kontak tidak valid' USING ERRCODE = '22023';
  END IF;

  v_history_mode := COALESCE(NULLIF(BTRIM(p_history_mode), ''), 'self_only');
  IF v_history_mode NOT IN ('self_only', 'both_sides') THEN
    RAISE EXCEPTION 'Mode riwayat hapus kontak tidak didukung: %', v_history_mode
      USING ERRCODE = '22023';
  END IF;

  -- Kunci baris kontak pasangan secara deterministik agar penghapusan konkuren
  -- dari kedua sisi terserialisasi dan berakhir idempoten.
  PERFORM 1
  FROM public.user_contacts uc
  WHERE (uc.user_id = v_caller_id AND uc.contact_user_id = p_contact_user_id)
     OR (uc.user_id = p_contact_user_id AND uc.contact_user_id = v_caller_id)
  ORDER BY uc.user_id, uc.contact_user_id
  FOR UPDATE;

  GET DIAGNOSTICS v_locked_contacts = ROW_COUNT;

  IF v_locked_contacts = 0 THEN
    RETURN jsonb_build_object(
      'deleted', FALSE,
      'history_mode', v_history_mode,
      'deleted_room_ids', '[]'::JSONB,
      'cleared_room_ids', '[]'::JSONB,
      'preserved_guardian_room_ids', '[]'::JSONB,
      'preserved_legal_hold_room_ids', '[]'::JSONB
    );
  END IF;

  -- Kunci baris guardians pasangan sebelum mengevaluasi status aktif.
  PERFORM 1
  FROM public.guardians g
  WHERE (g.owner_id = v_caller_id AND g.guardian_id = p_contact_user_id)
     OR (g.owner_id = p_contact_user_id AND g.guardian_id = v_caller_id)
  ORDER BY g.id
  FOR SHARE;

  SELECT EXISTS (
    SELECT 1
    FROM public.guardians g
    WHERE g.status = 'active'
      AND (
        (g.owner_id = v_caller_id AND g.guardian_id = p_contact_user_id)
        OR (g.owner_id = p_contact_user_id AND g.guardian_id = v_caller_id)
      )
  ) INTO v_has_active_guardian;

  -- Kumpulkan & kunci hanya room bilateral tepat kedua pihak ('normal' / 'guardian').
  FOR v_room_rec IN
    SELECT cr.id, cr.room_type
    FROM public.chat_rooms cr
    WHERE cr.room_type IN ('normal', 'guardian')
      AND EXISTS (
        SELECT 1
        FROM public.room_participants rp1
        WHERE rp1.room_id = cr.id
          AND rp1.profile_id = v_caller_id
      )
      AND EXISTS (
        SELECT 1
        FROM public.room_participants rp2
        WHERE rp2.room_id = cr.id
          AND rp2.profile_id = p_contact_user_id
      )
      AND NOT EXISTS (
        SELECT 1
        FROM public.room_participants rp3
        WHERE rp3.room_id = cr.id
          AND rp3.profile_id NOT IN (v_caller_id, p_contact_user_id)
      )
    ORDER BY cr.id
    FOR UPDATE OF cr
  LOOP
    IF v_room_rec.room_type = 'guardian' AND v_has_active_guardian THEN
      v_preserved_guardian_room_ids := array_append(
        v_preserved_guardian_room_ids,
        v_room_rec.id
      );
    ELSE
      v_target_room_ids := array_append(v_target_room_ids, v_room_rec.id);
    END IF;
  END LOOP;

  -- Kunci baris profiles kedua pihak secara deterministik (pola migrasi 163)
  -- sebelum membaca legal_hold_active agar terserialisasi terhadap admin_set_legal_hold.
  PERFORM 1
  FROM public.profiles p
  WHERE p.id IN (v_caller_id, p_contact_user_id)
  ORDER BY p.id ASC
  FOR SHARE;

  SELECT EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE p.id IN (v_caller_id, p_contact_user_id)
      AND COALESCE(p.legal_hold_active, FALSE) = TRUE
  ) INTO v_is_legal_hold;

  -- Hapus kontak dan undangan kedua arah (tanpa menyentuh guardians / user_blocks).
  -- Relasi kontak tetap diputus walaupun salah satu pihak berstatus legal_hold_active.
  DELETE FROM public.user_contacts
  WHERE (user_id = v_caller_id AND contact_user_id = p_contact_user_id)
     OR (user_id = p_contact_user_id AND contact_user_id = v_caller_id);

  DELETE FROM public.chat_requests
  WHERE (sender_id = v_caller_id AND receiver_id = p_contact_user_id)
     OR (sender_id = p_contact_user_id AND receiver_id = v_caller_id);

  IF v_is_legal_hold THEN
    -- Legal Hold melindungi seluruh room bukti bilateral; lewati pemrosesan
    -- room sasaran pada mode mana pun dan kembalikan di preserved_legal_hold_room_ids.
    -- Room guardian aktif tetap hanya di preserved_guardian_room_ids (tidak dobel).
    v_preserved_legal_hold_room_ids := v_target_room_ids;

  ELSIF v_history_mode = 'self_only' AND cardinality(v_target_room_ids) > 0 THEN
    FOREACH v_room_id IN ARRAY v_target_room_ids
    LOOP
      UPDATE public.room_participants
      SET deleted_at = v_now,
          history_cleared_at = GREATEST(
            COALESCE(history_cleared_at, '-infinity'::timestamptz),
            v_now
          )
      WHERE room_id = v_room_id
        AND profile_id = v_caller_id;

      INSERT INTO public.hidden_messages (profile_id, message_id)
      SELECT v_caller_id, m.id
      FROM public.messages m
      WHERE m.room_id = v_room_id
      ON CONFLICT (profile_id, message_id) DO NOTHING;

      INSERT INTO public.hidden_calls (profile_id, call_id)
      SELECT v_caller_id, c.id
      FROM public.calls c
      WHERE c.room_id = v_room_id
      ON CONFLICT (profile_id, call_id) DO NOTHING;
    END LOOP;

    v_cleared_room_ids := v_target_room_ids;

  ELSIF v_history_mode = 'both_sides' AND cardinality(v_target_room_ids) > 0 THEN
    -- Best-effort hapus objek media segera dengan pola pencocokan migrasi 123.
    -- Kegagalan storage dicatat sebagai WARNING dan ditangani oleh orphan purge 123.
    BEGIN
      DELETE FROM storage.objects o
      WHERE o.bucket_id = 'chat-media'
        AND EXISTS (
          SELECT 1
          FROM public.messages m
          WHERE m.room_id = ANY(v_target_room_ids)
            AND m.media_url IS NOT NULL
            AND strpos(m.media_url, '/chat-media/' || o.name) > 0
        );
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'delete_contact_and_chat storage cleanup failed: %', SQLERRM;
    END;

    DELETE FROM public.chat_rooms
    WHERE id = ANY(v_target_room_ids);

    v_deleted_room_ids := v_target_room_ids;
  END IF;

  RETURN jsonb_build_object(
    'deleted', TRUE,
    'history_mode', v_history_mode,
    'deleted_room_ids', COALESCE(to_jsonb(v_deleted_room_ids), '[]'::JSONB),
    'cleared_room_ids', COALESCE(to_jsonb(v_cleared_room_ids), '[]'::JSONB),
    'preserved_guardian_room_ids', COALESCE(to_jsonb(v_preserved_guardian_room_ids), '[]'::JSONB),
    'preserved_legal_hold_room_ids', COALESCE(to_jsonb(v_preserved_legal_hold_room_ids), '[]'::JSONB)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.delete_contact_and_chat(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_contact_and_chat(UUID, TEXT) TO authenticated;

-- ── 3. Perbaikan SKDM pada get_or_create_direct_room (diff dari 189) ─────────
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
  v_group_basis_only BOOLEAN := FALSE;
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
      v_group_basis_only := TRUE;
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
  -- normal (bukan jalur sesama anggota grup/SKDM) -> bilateral;
  -- guardian -> inisiator saja (pertahankan perilaku 178).
  IF requested_room_type = 'normal' THEN
    IF NOT v_group_basis_only THEN
      INSERT INTO public.user_contacts (user_id, contact_user_id, updated_at)
      VALUES
        (current_user_id, other_user_id, NOW()),
        (other_user_id, current_user_id, NOW())
      ON CONFLICT (user_id, contact_user_id) DO NOTHING;
    END IF;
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

COMMIT;
