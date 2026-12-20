-- Migrasi 165: Pensiun `public.profiles.e2ee_key_backup` (identitas device-only).
--
-- ALASAN KEAMANAN:
-- Identitas E2EE MEKAAR bersifat device-only (keputusan terkunci D-5 A1).
-- Kolom `e2ee_key_backup` sebelumnya menyimpan private key terbungkus PIN
-- 6-digit (ruang brute-force offline ~10^6) tanpa lagi dipakai jalur restore.
--
-- URUTAN RILIS (keputusan terkunci):
-- 1. Terbitkan klien yang sudah tidak membaca/menulis `e2ee_key_backup`
--    (seluruh API backup/restore PIN, `needsRestore`, dan kolom select profil
--    sudah dihapus pada klien ini).
-- 2. Setelah klien terbit, jalankan migrasi 165 ini untuk mengosongkan seluruh
--    blob lama dan memasang trigger `BEFORE INSERT OR UPDATE` agar klien versi
--    lama tidak dapat menulis ulang `e2ee_key_backup`.
-- 3. Kolom dipertahankan bernilai NULL (bukan DROP COLUMN) agar query SELECT
--    dari klien lama yang belum diperbarui tidak gagal schema error.

BEGIN;

-- 1. Kosongkan seluruh blob backup E2EE lama di server.
UPDATE public.profiles
SET e2ee_key_backup = NULL
WHERE e2ee_key_backup IS NOT NULL;

-- 2. Fungsi trigger: paksa `NEW.e2ee_key_backup` selalu NULL pada setiap
--    INSERT/UPDATE. Menggunakan SECURITY INVOKER dan search_path tetap;
--    tidak menambahkan GRANT baru.
CREATE OR REPLACE FUNCTION public.enforce_null_e2ee_key_backup()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
BEGIN
  NEW.e2ee_key_backup := NULL;
  RETURN NEW;
END;
$$;

-- 3. Pasang trigger idempoten pada `public.profiles`.
DROP TRIGGER IF EXISTS trg_profiles_enforce_null_e2ee_key_backup ON public.profiles;

CREATE TRIGGER trg_profiles_enforce_null_e2ee_key_backup
BEFORE INSERT OR UPDATE ON public.profiles
FOR EACH ROW
EXECUTE FUNCTION public.enforce_null_e2ee_key_backup();

COMMIT;
