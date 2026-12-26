-- ==============================================================================
-- Migration: 195_group_invitations_replica_identity_full.sql
-- Description:
-- Mengaktifkan identitas replika penuh (relreplident = 'f') pada tabel
-- public.group_invitations agar event DELETE Supabase Realtime menyertakan
-- kolom invitee_id untuk filter penerima. Tidak mengubah skema, RLS, RPC,
-- cron, maupun publication.
-- ==============================================================================

ALTER TABLE public.group_invitations REPLICA IDENTITY FULL;
