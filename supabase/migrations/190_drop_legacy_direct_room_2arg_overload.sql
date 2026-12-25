-- ==============================================================================
-- Migration: 190_drop_legacy_direct_room_2arg_overload.sql
--
-- Menghapus overload lama `public.get_or_create_direct_room(UUID, TEXT)`
-- (migrasi 05) yang sebelumnya dicabut hak EXECUTE-nya pada migrasi 189.
--
-- Karena overload aktif `public.get_or_create_direct_room(UUID, TEXT, BOOLEAN)`
-- memiliki `DEFAULT TRUE` pada argumen ke-3, keberadaan kedua overload secara
-- bersamaan menyebabkan PostgreSQL melempar `42725` (`ambiguous_function`) saat
-- dipanggil dengan 2 argumen sebelum mengecek ACL. Dengan menghapus overload
-- 2 argumen:
-- 1. Hanya satu fungsi `public.get_or_create_direct_room` yang tersisa (3 argumen,
--    dilindungi seluruh gerbang F-4 migrasi 188/189).
-- 2. Panggilan 2 argumen tidak lagi ambigu dan terarah ke overload 3 argumen
--    yang menolak pihak tanpa dasar sah dengan `42501`.
-- ==============================================================================

DROP FUNCTION IF EXISTS public.get_or_create_direct_room(UUID, TEXT);
