-- ==============================================================================
-- Migration 176: Protokol v2 — Pastikan kolom signature OTK, device_epoch, &
--                indeks idx_v2_otk_available pada tabel yang sudah lebih dulu ada
--
-- Latar belakang:
-- Database produksi sudah memiliki public.v2_one_time_prekeys dan
-- public.v2_identity_bundles dari versi awal migrasi 166 sebelum kolom
-- `signature` dan indeks per-`device_id` ditambahkan. Saat migrasi 172
-- dijalankan, CREATE TABLE IF NOT EXISTS dan CREATE INDEX IF NOT EXISTS
-- melewati tabel/indeks lama sehingga publish_v2_prekey_bundle gagal 42703.
-- ==============================================================================

BEGIN;

ALTER TABLE public.v2_one_time_prekeys
  ADD COLUMN IF NOT EXISTS signature TEXT NOT NULL DEFAULT '';

ALTER TABLE public.v2_identity_bundles
  ADD COLUMN IF NOT EXISTS device_epoch BIGINT NOT NULL DEFAULT 1;

DROP INDEX IF EXISTS public.idx_v2_otk_available;
CREATE INDEX idx_v2_otk_available
  ON public.v2_one_time_prekeys (profile_id, device_id, key_kind, created_at)
  WHERE consumed_at IS NULL;

COMMIT;
