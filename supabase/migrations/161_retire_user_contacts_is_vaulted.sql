-- Migrasi 161: Pensiun bendera `is_vaulted` & `vault_slot` dari cloud (`public.user_contacts`).
-- CATATAN URUTAN: Jalankan migrasi ini HANYA sesudah klien pemanen Fase 3 terbit
-- dan memanen bendera `is_vaulted` ke penyimpanan aman lokal pengguna.

BEGIN;

-- 1. Hapus kedua overload RPC `set_contact_vault_status` (migrasi 97 & 99) dan `delete_vault_slot`.
DROP FUNCTION IF EXISTS public.set_contact_vault_status(UUID, BOOLEAN);
DROP FUNCTION IF EXISTS public.set_contact_vault_status(UUID, BOOLEAN, SMALLINT);
DROP FUNCTION IF EXISTS public.delete_vault_slot(SMALLINT);

-- 2. Buat ulang `public.user_contacts_view` tanpa `c.is_vaulted` dan `c.vault_slot`.
DROP VIEW IF EXISTS public.user_contacts_view;

CREATE VIEW public.user_contacts_view
WITH (security_invoker = true, security_barrier = true)
AS
SELECT
  c.id,
  c.user_id,
  c.contact_user_id,
  c.alias_name,
  c.created_at,
  p.username,
  p.full_name,
  p.display_name,
  p.avatar_url,
  p.bio,
  EXISTS (
    SELECT 1 FROM public.guardians g
    WHERE (g.owner_id = c.user_id AND g.guardian_id = c.contact_user_id AND g.status = 'active' AND (g.expires_at IS NULL OR g.expires_at > now()))
       OR (g.guardian_id = c.user_id AND g.owner_id = c.contact_user_id AND g.status = 'active' AND (g.expires_at IS NULL OR g.expires_at > now()))
  ) AS is_guardian
FROM public.user_contacts c
JOIN public.public_profiles p ON p.id = c.contact_user_id;

REVOKE ALL ON public.user_contacts_view FROM anon, PUBLIC;
GRANT SELECT ON public.user_contacts_view TO authenticated;

-- 3. Hapus index terkait `is_vaulted` dan `vault_slot`.
DROP INDEX IF EXISTS public.idx_user_contacts_user_vaulted;
DROP INDEX IF EXISTS public.idx_user_contacts_vault_slot;

-- 4. Kosongkan lalu hapus kolom `is_vaulted` dan `vault_slot` dari `public.user_contacts`.
ALTER TABLE public.user_contacts
  DROP COLUMN IF EXISTS is_vaulted,
  DROP COLUMN IF EXISTS vault_slot;

COMMIT;
