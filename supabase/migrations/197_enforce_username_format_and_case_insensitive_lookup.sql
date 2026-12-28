-- ============================================================================
-- MEKAAR 3.0 Migration 197: Enforce Username Format (a-z, 0-9, ., -)
-- & Case-Insensitive Uniqueness / Lookup
--
-- Aturan baku username baru:
--   - Panjang 3–30 karakter
--   - Hanya huruf kecil (a-z), angka (0-9), titik (.), dan tanda hubung (-)
--   - Tanpa spasi, tanpa huruf besar, tanpa tanda baca lain
--   - Unik secara case-insensitive (lower(username))
--   - Pencarian publik (search_public_profiles) cocok secara case-insensitive
--     dan mentoleransi prefiks '@', tetap exact match (anti-enumerasi).
-- ============================================================================

BEGIN;

-- 1. Trigger guard format username untuk setiap INSERT / perubahan username baru.
--    Tidak memblokir pembaruan kolom profil lain pada akun lama (UPDATE dengan
--    NEW.username IS NOT DISTINCT FROM OLD.username dilewatkan).
CREATE OR REPLACE FUNCTION public.guard_username_format()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.username IS NOT DISTINCT FROM OLD.username THEN
    RETURN NEW;
  END IF;

  IF NEW.username IS NULL OR NEW.username = '' THEN
    RETURN NEW;
  END IF;

  IF NEW.username !~ '^[a-z0-9.-]{3,30}$' THEN
    RAISE EXCEPTION
      'Format username tidak valid: hanya boleh 3-30 karakter huruf kecil (a-z), angka (0-9), titik (.), dan tanda hubung (-), tanpa spasi.'
      USING ERRCODE = '22023';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_username_format ON public.profiles;
CREATE TRIGGER trg_guard_username_format
  BEFORE INSERT OR UPDATE OF username ON public.profiles
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_username_format();

-- 2. Indeks unik case-insensitive pada profiles.username agar variasi huruf
--    besar/kecil (mis. 'budi' vs 'Budi') tidak pernah bisa duplikat di DB.
CREATE UNIQUE INDEX IF NOT EXISTS idx_profiles_username_lower_unique
  ON public.profiles (lower(username))
  WHERE username IS NOT NULL AND trim(username) <> '';

-- 3. Perbarui handle_new_user() agar fallback email (mis. OAuth tanpa metadata
--    username) selalu disanitasi ke pola [a-z0-9.-]{3,30}, sementara metadata
--    username dari registrasi email diteruskan apa adanya untuk divalidasi
--    secara ketat oleh trg_guard_username_format.
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_meta_username TEXT;
  v_fallback TEXT;
  v_username TEXT;
BEGIN
  v_meta_username := NULLIF(NEW.raw_user_meta_data->>'username', '');

  IF v_meta_username IS NOT NULL THEN
    v_username := v_meta_username;
  ELSE
    v_fallback := regexp_replace(
      lower(COALESCE(split_part(NEW.email, '@', 1), '')),
      '[^a-z0-9.-]',
      '',
      'g'
    );
    IF length(v_fallback) < 3 THEN
      v_fallback := 'u' || substr(replace(NEW.id::text, '-', ''), 1, 8);
    END IF;
    v_username := substr(v_fallback, 1, 30);
  END IF;

  INSERT INTO public.profiles (id, username, email, pin_hash)
  VALUES (
    NEW.id,
    v_username,
    NEW.email,
    ''
  )
  ON CONFLICT (id) DO UPDATE SET
    username = COALESCE(
      NULLIF(EXCLUDED.username, ''),
      profiles.username
    ),
    email = EXCLUDED.email;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- 4. Perbarui is_username_available() agar menolak format di luar [a-z0-9.-]{3,30}
--    sekaligus menghormati keunikan case-insensitive dan tombstone 30 hari.
CREATE OR REPLACE FUNCTION public.is_username_available(p_username text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_taken boolean;
BEGIN
  IF p_username IS NULL OR p_username !~ '^[a-z0-9.-]{3,30}$' THEN
    RETURN false;
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE lower(username) = p_username
  ) OR EXISTS (
    SELECT 1 FROM public.deleted_username_tombstones
    WHERE username_lower = p_username
      AND expires_at > now()
  ) INTO v_taken;

  RETURN NOT v_taken;
END;
$$;

REVOKE ALL ON FUNCTION public.is_username_available(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_username_available(text) TO anon, authenticated, service_role;

-- 5. Perbarui search_public_profiles() agar pencarian username cocok secara
--    case-insensitive dan mentoleransi prefiks '@' tanpa membuka wildcard.
CREATE OR REPLACE FUNCTION public.search_public_profiles(search_query TEXT)
RETURNS TABLE (
  id UUID,
  username TEXT,
  full_name TEXT,
  display_name TEXT,
  avatar_url TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_clean TEXT;
BEGIN
  v_clean := lower(trim(leading '@' from trim(COALESCE(search_query, ''))));

  IF auth.uid() IS NULL OR length(v_clean) < 2 THEN
    RETURN;
  END IF;

  RETURN QUERY
  SELECT
    p.id,
    p.username,
    p.full_name,
    p.display_name,
    p.avatar_url
  FROM public.profiles AS p
  WHERE lower(p.username) = v_clean
  ORDER BY p.username ASC
  LIMIT 10;
END;
$$;

REVOKE ALL ON FUNCTION public.search_public_profiles(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.search_public_profiles(TEXT) TO authenticated;

COMMIT;
