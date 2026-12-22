-- ==============================================================================
-- Migration: 178_fix_bilateral_contacts_and_accept_rpc.sql
-- Description:
-- 1. RPC `accept_chat_request_bilateral(p_request_id)` SECURITY DEFINER untuk
--    menyetujui permintaan chat dan mendaftarkan kedua pihak ke `user_contacts`
--    secara atomik (menghindari penolakan RLS `auth.uid() = user_id` pada upsert
--    bilateral 2 baris dari klien).
-- 2. Perbarui `get_or_create_direct_room` agar pada room `normal` kedua pihak
--    terdaftar bilateral di `user_contacts` (bukan hanya inisiator).
-- 3. Backfill idempoten `user_contacts` dari `chat_requests` berstatus
--    `accepted` dan dari peserta aktif `chat_rooms` bertipe `normal` yang tidak
--    saling memblokir.
-- 4. Tambahkan `public.user_contacts` ke publikasi `supabase_realtime`.
-- ==============================================================================

-- 1. RPC accept_chat_request_bilateral
CREATE OR REPLACE FUNCTION public.accept_chat_request_bilateral(p_request_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
  v_sender_id UUID;
  v_receiver_id UUID;
  v_status TEXT;
BEGIN
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

  SELECT sender_id, receiver_id, status
  INTO v_sender_id, v_receiver_id, v_status
  FROM public.chat_requests
  WHERE id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Chat request not found' USING ERRCODE = 'P0002';
  END IF;

  IF v_receiver_id <> v_caller_id THEN
    RAISE EXCEPTION 'Only receiver can accept chat request' USING ERRCODE = '42501';
  END IF;

  IF v_status NOT IN ('pending', 'accepted') THEN
    RAISE EXCEPTION 'Chat request cannot be accepted from status %', v_status
      USING ERRCODE = '22023';
  END IF;

  UPDATE public.chat_requests
  SET status = 'accepted',
      updated_at = NOW()
  WHERE id = p_request_id;

  IF v_sender_id <> v_receiver_id THEN
    INSERT INTO public.user_contacts (user_id, contact_user_id, updated_at)
    VALUES
      (v_receiver_id, v_sender_id, NOW()),
      (v_sender_id, v_receiver_id, NOW())
    ON CONFLICT (user_id, contact_user_id) DO NOTHING;
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'sender_id', v_sender_id,
    'receiver_id', v_receiver_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.accept_chat_request_bilateral(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.accept_chat_request_bilateral(UUID) TO authenticated;

-- 2. Update get_or_create_direct_room agar room normal mendaftarkan kontak bilateral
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

  -- Pastikan kontak terdaftar di tabel user_contacts:
  -- normal -> bilateral; guardian -> inisiator saja (pertahankan perilaku lama).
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

  INSERT INTO public.chat_rooms (room_type)
  VALUES (requested_room_type)
  RETURNING id INTO new_room_id;

  INSERT INTO public.room_participants (room_id, profile_id, screenshot_protection_enabled)
  VALUES
    (new_room_id, current_user_id, p_screenshot_protection),
    (new_room_id, other_user_id, p_screenshot_protection);

  RETURN new_room_id;
END;
$$;

REVOKE ALL ON FUNCTION public.get_or_create_direct_room(UUID, TEXT, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_or_create_direct_room(UUID, TEXT, BOOLEAN) TO authenticated;

-- 3. Backfill idempoten dari chat_requests berstatus 'accepted' (tidak saling blokir)
INSERT INTO public.user_contacts (user_id, contact_user_id, created_at, updated_at)
SELECT DISTINCT
  pairs.u1,
  pairs.u2,
  pairs.ts,
  NOW()
FROM (
  SELECT cr.receiver_id AS u1, cr.sender_id AS u2, COALESCE(cr.updated_at, cr.created_at, NOW()) AS ts
  FROM public.chat_requests cr
  WHERE cr.status = 'accepted'
    AND cr.sender_id <> cr.receiver_id
  UNION ALL
  SELECT cr.sender_id AS u1, cr.receiver_id AS u2, COALESCE(cr.updated_at, cr.created_at, NOW()) AS ts
  FROM public.chat_requests cr
  WHERE cr.status = 'accepted'
    AND cr.sender_id <> cr.receiver_id
) AS pairs
JOIN public.profiles p1 ON p1.id = pairs.u1
JOIN public.profiles p2 ON p2.id = pairs.u2
WHERE NOT EXISTS (
  SELECT 1
  FROM public.user_blocks ub
  WHERE (ub.blocker_id = pairs.u1 AND ub.blocked_id = pairs.u2)
     OR (ub.blocker_id = pairs.u2 AND ub.blocked_id = pairs.u1)
)
ON CONFLICT (user_id, contact_user_id) DO NOTHING;

-- 4. Backfill idempoten dari peserta aktif room 'normal' (kedua sisi deleted_at IS NULL, tidak saling blokir)
INSERT INTO public.user_contacts (user_id, contact_user_id, created_at, updated_at)
SELECT DISTINCT
  rp1.profile_id AS user_id,
  rp2.profile_id AS contact_user_id,
  COALESCE(rp1.joined_at, NOW()) AS created_at,
  NOW() AS updated_at
FROM public.room_participants rp1
JOIN public.room_participants rp2
  ON rp1.room_id = rp2.room_id
 AND rp1.profile_id <> rp2.profile_id
JOIN public.chat_rooms cr
  ON cr.id = rp1.room_id
JOIN public.profiles p1 ON p1.id = rp1.profile_id
JOIN public.profiles p2 ON p2.id = rp2.profile_id
WHERE cr.room_type = 'normal'
  AND rp1.deleted_at IS NULL
  AND rp2.deleted_at IS NULL
  AND NOT EXISTS (
    SELECT 1
    FROM public.user_blocks ub
    WHERE (ub.blocker_id = rp1.profile_id AND ub.blocked_id = rp2.profile_id)
       OR (ub.blocker_id = rp2.profile_id AND ub.blocked_id = rp1.profile_id)
  )
ON CONFLICT (user_id, contact_user_id) DO NOTHING;

-- 5. Tambahkan public.user_contacts ke publikasi supabase_realtime
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime'
  ) AND NOT EXISTS (
    SELECT 1 FROM pg_publication_tables
    WHERE pubname = 'supabase_realtime'
      AND schemaname = 'public'
      AND tablename = 'user_contacts'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.user_contacts;
  END IF;
END;
$$;
