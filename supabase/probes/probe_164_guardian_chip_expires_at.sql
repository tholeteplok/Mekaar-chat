-- Probe SQL 164: Verifikasi penyaringan `expires_at` pada `public.user_contacts_view`
-- (`is_guardian` tidak aktif untuk hubungan guardian yang sudah kedaluwarsa).
--
-- Prasyarat:
--   1. Jalankan di Supabase SQL Editor (role postgres/service_role) setelah
--      menerapkan migrasi `164_guardian_chip_expires_at.sql`.
--   2. Minimal terdapat 2 profil di `auth.users` / `public.public_profiles`.
--   3. Aman dijalankan berulang kali (dibungkus `BEGIN ... ROLLBACK`).
--
-- Hasil diharapkan: seluruh 5 skenario bernilai `PASS`.

BEGIN;

CREATE TEMP TABLE _probe_results (
  skenario TEXT NOT NULL,
  hasil TEXT NOT NULL,
  detail TEXT NOT NULL
);

DO $$
DECLARE
  v_owner UUID;
  v_contact UUID;
  v_is_guardian BOOLEAN;
  v_anon_denied BOOLEAN := FALSE;
BEGIN
  SELECT id INTO v_owner FROM public.public_profiles ORDER BY created_at ASC LIMIT 1;
  SELECT id INTO v_contact FROM public.public_profiles WHERE id <> v_owner ORDER BY created_at ASC LIMIT 1;

  IF v_owner IS NULL OR v_contact IS NULL THEN
    INSERT INTO _probe_results VALUES (
      'prasyarat_dua_profil',
      'FAIL',
      'Butuh minimal 2 baris pada public.public_profiles'
    );
    RETURN;
  END IF;

  DELETE FROM public.guardians
  WHERE (owner_id = v_owner AND guardian_id = v_contact)
     OR (owner_id = v_contact AND guardian_id = v_owner);

  DELETE FROM public.user_contacts
  WHERE user_id = v_owner AND contact_user_id = v_contact;

  INSERT INTO public.user_contacts (user_id, contact_user_id)
  VALUES (v_owner, v_contact);

  -- 1. Aktif & belum kedaluwarsa (expires_at > now()) -> is_guardian = true
  INSERT INTO public.guardians (owner_id, guardian_id, status, expires_at)
  VALUES (v_owner, v_contact, 'active', now() + interval '1 day');

  SELECT is_guardian INTO v_is_guardian
  FROM public.user_contacts_view
  WHERE user_id = v_owner AND contact_user_id = v_contact;

  INSERT INTO _probe_results VALUES (
    'active_not_expired_is_guardian_true',
    CASE WHEN v_is_guardian IS TRUE THEN 'PASS' ELSE 'FAIL' END,
    'is_guardian=' || COALESCE(v_is_guardian::TEXT, 'null')
  );

  -- 2. Aktif tapi sudah kedaluwarsa (expires_at < now()) -> is_guardian = false
  UPDATE public.guardians
  SET expires_at = now() - interval '1 minute'
  WHERE owner_id = v_owner AND guardian_id = v_contact;

  SELECT is_guardian INTO v_is_guardian
  FROM public.user_contacts_view
  WHERE user_id = v_owner AND contact_user_id = v_contact;

  INSERT INTO _probe_results VALUES (
    'active_expired_is_guardian_false',
    CASE WHEN v_is_guardian IS FALSE THEN 'PASS' ELSE 'FAIL' END,
    'is_guardian=' || COALESCE(v_is_guardian::TEXT, 'null')
  );

  -- 3. Aktif & expires_at NULL (permanen) -> is_guardian = true
  --    (Pulihkan status = 'active' karena skenario 2 memicu trigger_active_guardian_expiry)
  UPDATE public.guardians
  SET status = 'active', expires_at = NULL
  WHERE owner_id = v_owner AND guardian_id = v_contact;

  SELECT is_guardian INTO v_is_guardian
  FROM public.user_contacts_view
  WHERE user_id = v_owner AND contact_user_id = v_contact;

  INSERT INTO _probe_results VALUES (
    'active_null_expires_is_guardian_true',
    CASE WHEN v_is_guardian IS TRUE THEN 'PASS' ELSE 'FAIL' END,
    'is_guardian=' || COALESCE(v_is_guardian::TEXT, 'null')
  );

  -- 4. Status bukan 'active' -> is_guardian = false
  UPDATE public.guardians
  SET status = 'pending', expires_at = now() + interval '1 day'
  WHERE owner_id = v_owner AND guardian_id = v_contact;

  SELECT is_guardian INTO v_is_guardian
  FROM public.user_contacts_view
  WHERE user_id = v_owner AND contact_user_id = v_contact;

  INSERT INTO _probe_results VALUES (
    'non_active_status_is_guardian_false',
    CASE WHEN v_is_guardian IS FALSE THEN 'PASS' ELSE 'FAIL' END,
    'is_guardian=' || COALESCE(v_is_guardian::TEXT, 'null')
  );

  -- 5. anon ditolak SELECT pada public.user_contacts_view
  SELECT NOT has_table_privilege('anon', 'public.user_contacts_view', 'SELECT')
  INTO v_anon_denied;

  INSERT INTO _probe_results VALUES (
    'anon_denied_select_user_contacts_view',
    CASE WHEN v_anon_denied THEN 'PASS' ELSE 'FAIL' END,
    'anon_denied=' || v_anon_denied
  );
END $$;

SELECT skenario, hasil, detail FROM _probe_results;

ROLLBACK;
