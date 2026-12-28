-- ============================================================================
-- MEKAAR 3.0 Migration 197: Enforce Username Format (a-z, 0-9, maks. 1 . atau -)
-- & Case-Insensitive Uniqueness / Lookup + Fallback OAuth Anti-Tabrakan
--
-- Aturan baku username baru:
--   - Panjang 6–30 karakter
--   - Hanya huruf kecil (a-z) dan angka (0-9), wajib diawali dan diakhiri
--     huruf/angka, dengan maksimal satu titik (.) atau tanda hubung (-) total
--     di tengah: ^[a-z0-9]+([.-][a-z0-9]+)?$
--   - Tanpa spasi, tanpa huruf besar, tanpa tanda baca lain
--   - Unik secara case-insensitive (lower(username))
--   - Pencarian publik (search_public_profiles) cocok secara case-insensitive
--     dan mentoleransi prefiks '@', tetap exact match (anti-enumerasi).
--   - Akun legacy tidak diubah paksa dan tetap dapat memperbarui kolom profil
--     selain username.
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

  IF length(NEW.username) < 6
     OR length(NEW.username) > 30
     OR NEW.username !~ '^[a-z0-9]+([.-][a-z0-9]+)?$' THEN
    RAISE EXCEPTION
      'Format username tidak valid: harus 6-30 karakter huruf kecil (a-z) dan angka (0-9), diawali dan diakhiri huruf/angka, maksimal satu titik (.) atau tanda hubung (-) di tengah, tanpa spasi.'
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

-- 3. Perbarui handle_new_user():
--    - Jalur metadata username eksplisit: diteruskan apa adanya untuk
--      divalidasi ketat oleh trg_guard_username_format (tanpa sanitasi diam-diam).
--    - Jalur fallback OAuth (tanpa metadata username): sanitasi awalan email
--      ke pola ketat 6-30 karakter (buang pemisah pinggir & pemisah setelah
--      pemisah pertama, potong <= 30 lalu buang pemisah ujung, fallback < 6 ke
--      basis u+id), plus loop anti-tabrakan maks 10 percobaan (cek profil aktif,
--      deleted_username_tombstones aktif, serta tangkap unique_violation balapan;
--      percobaan terakhir memakai basis u+id).
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_meta_username TEXT;
  v_id_base TEXT;
  v_raw TEXT;
  v_first_sep TEXT[];
  v_base TEXT;
  v_prefix TEXT;
  v_suffix TEXT;
  v_candidate TEXT;
  v_attempt INTEGER;
  v_inserted BOOLEAN := FALSE;
BEGIN
  v_meta_username := NULLIF(NEW.raw_user_meta_data->>'username', '');

  -- Jalur metadata username eksplisit: pertahankan perilaku ketat tanpa sanitasi diam-diam
  IF v_meta_username IS NOT NULL THEN
    INSERT INTO public.profiles (id, username, email, pin_hash)
    VALUES (
      NEW.id,
      v_meta_username,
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
  END IF;

  -- Jalur fallback OAuth (tanpa metadata username): sanitasi + anti-tabrakan
  v_id_base := 'u' || substr(replace(NEW.id::text, '-', ''), 1, 8);

  v_raw := regexp_replace(
    lower(COALESCE(split_part(NEW.email, '@', 1), '')),
    '[^a-z0-9.-]',
    '',
    'g'
  );
  -- Buang titik/tanda hubung di awal dan akhir
  v_raw := regexp_replace(v_raw, '^[.-]+|[.-]+$', '', 'g');
  -- Pertahankan maksimal satu pemisah total (buang pemisah sesudah yang pertama)
  v_first_sep := regexp_match(v_raw, '^([a-z0-9]+[.-])(.*)');
  IF v_first_sep IS NOT NULL THEN
    v_raw := v_first_sep[1] || regexp_replace(v_first_sep[2], '[.-]', '', 'g');
  END IF;
  -- Potong maks 30 karakter lalu buang lagi pemisah di akhir hasil potongan
  v_raw := substr(v_raw, 1, 30);
  v_raw := regexp_replace(v_raw, '[.-]+$', '', 'g');

  IF length(v_raw) < 6 OR v_raw !~ '^[a-z0-9]+([.-][a-z0-9]+)?$' THEN
    v_base := v_id_base;
  ELSE
    v_base := v_raw;
  END IF;

  FOR v_attempt IN 0..9 LOOP
    IF v_attempt = 0 THEN
      v_candidate := v_base;
    ELSIF v_attempt < 9 THEN
      v_suffix := substr(
        md5(
          NEW.id::text || ':' || v_attempt::text || ':' ||
          clock_timestamp()::text || ':' || random()::text
        ),
        1,
        4
      );
      v_prefix := regexp_replace(
        substr(v_base, 1, 30 - length(v_suffix)),
        '[.-]+$',
        '',
        'g'
      );
      v_candidate := v_prefix || v_suffix;
      IF length(v_candidate) < 6
         OR length(v_candidate) > 30
         OR v_candidate !~ '^[a-z0-9]+([.-][a-z0-9]+)?$' THEN
        v_candidate := v_id_base || v_suffix;
      END IF;
    ELSE
      -- Percobaan terakhir (ke-10): pakai basis u+id
      IF v_base <> v_id_base
         AND NOT EXISTS (
           SELECT 1 FROM public.profiles
           WHERE lower(username) = v_id_base AND id <> NEW.id
         )
         AND NOT EXISTS (
           SELECT 1 FROM public.deleted_username_tombstones
           WHERE username_lower = v_id_base AND expires_at > now()
         ) THEN
        v_candidate := v_id_base;
      ELSE
        v_suffix := substr(replace(gen_random_uuid()::text, '-', ''), 1, 6);
        v_candidate := v_id_base || v_suffix;
      END IF;
    END IF;

    -- Hindari tabrakan dengan profil aktif maupun tombstone yang masih berlaku
    IF EXISTS (
      SELECT 1 FROM public.profiles
      WHERE lower(username) = v_candidate AND id <> NEW.id
    ) OR EXISTS (
      SELECT 1 FROM public.deleted_username_tombstones
      WHERE username_lower = v_candidate AND expires_at > now()
    ) THEN
      CONTINUE;
    END IF;

    BEGIN
      INSERT INTO public.profiles (id, username, email, pin_hash)
      VALUES (
        NEW.id,
        v_candidate,
        NEW.email,
        ''
      )
      ON CONFLICT (id) DO UPDATE SET
        username = COALESCE(
          NULLIF(profiles.username, ''),
          EXCLUDED.username
        ),
        email = EXCLUDED.email;

      v_inserted := TRUE;
      EXIT;
    EXCEPTION WHEN unique_violation THEN
      -- Tabrakan balapan (concurrent signup) pada jalur fallback: coba sufiks baru
      CONTINUE;
    END;
  END LOOP;

  IF NOT v_inserted THEN
    -- Jaring pengaman pamungkas bila seluruh 10 percobaan bentrok balapan
    v_candidate := v_id_base || substr(replace(gen_random_uuid()::text, '-', ''), 1, 12);
    INSERT INTO public.profiles (id, username, email, pin_hash)
    VALUES (
      NEW.id,
      v_candidate,
      NEW.email,
      ''
    )
    ON CONFLICT (id) DO UPDATE SET
      username = COALESCE(
        NULLIF(profiles.username, ''),
        EXCLUDED.username
      ),
      email = EXCLUDED.email;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- 4. Perbarui is_username_available() agar menegakkan aturan format yang sama
--    persis (6-30 karakter, ^[a-z0-9]+([.-][a-z0-9]+)?$) sekaligus menghormati
--    keunikan case-insensitive dan tombstone 30 hari.
CREATE OR REPLACE FUNCTION public.is_username_available(p_username text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_taken boolean;
BEGIN
  IF p_username IS NULL
     OR length(p_username) < 6
     OR length(p_username) > 30
     OR p_username !~ '^[a-z0-9]+([.-][a-z0-9]+)?$' THEN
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
