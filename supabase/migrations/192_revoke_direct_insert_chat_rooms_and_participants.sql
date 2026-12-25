-- ==============================================================================
-- Migration: 192_revoke_direct_insert_chat_rooms_and_participants.sql
--
-- Pensiun jalur INSERT langsung pada `public.chat_rooms` dan
-- `public.room_participants` untuk peran `PUBLIC`, `anon`, dan `authenticated`.
-- Seluruh pembuatan ruang langsung, grup, dan penambahan peserta wajib melalui
-- RPC SECURITY DEFINER:
--   - public.get_or_create_direct_room(UUID, TEXT, BOOLEAN)
--   - public.create_group_room(TEXT, TEXT, TEXT, UUID[])
--   - public.add_group_members(UUID, UUID[])
--   - public.accept_group_invitation(UUID)
--
-- Catatan: Kebijakan dan grant SELECT / UPDATE / DELETE yang sudah ada tidak disentuh.
-- ==============================================================================

BEGIN;

DROP POLICY IF EXISTS "Authenticated users can insert chat rooms" ON public.chat_rooms;
DROP POLICY IF EXISTS "Users can insert chat rooms" ON public.chat_rooms;

DROP POLICY IF EXISTS "Strict room participant insertion guard" ON public.room_participants;
DROP POLICY IF EXISTS "Authenticated users can insert room participants" ON public.room_participants;
DROP POLICY IF EXISTS "Users can insert room participants" ON public.room_participants;

REVOKE INSERT ON TABLE public.chat_rooms FROM PUBLIC, anon, authenticated;
REVOKE INSERT ON TABLE public.room_participants FROM PUBLIC, anon, authenticated;

COMMIT;
