-- Migrasi 158: Perketat default mode ke 'guest' dan lengkapi REVOKE/GRANT pola DR-01.
--
-- Catatan arsitektur yang jujur:
-- Penyaringan mode ('master' / 'guest' / 'duress') lewat `whats_new_effective_mode()`
-- adalah PENYARING TAMPILAN berdasarkan header/klaim mode, bukan batas keamanan
-- kriptografis/otorisasi terpisah. Batas keamanan kerasnya adalah:
--   1) Role `anon` ditolak total pada tabel dan RPC.
--   2) Operasi tulis (INSERT/UPDATE/DELETE) hanya diizinkan untuk admin (`is_admin = true`)
--      dan `service_role`.

CREATE OR REPLACE FUNCTION public.whats_new_effective_mode()
RETURNS text
LANGUAGE plpgsql
STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_jwt_mode text;
  v_headers_raw text;
  v_header_mode text;
  v_mode text;
BEGIN
  v_jwt_mode := NULLIF(lower(trim(COALESCE(auth.jwt() ->> 'mekaar_mode', ''))), '');
  v_headers_raw := NULLIF(trim(COALESCE(current_setting('request.headers', true), '')), '');
  IF v_headers_raw IS NOT NULL THEN
    BEGIN
      v_header_mode := NULLIF(
        lower(trim(COALESCE((v_headers_raw::jsonb) ->> 'x-mekaar-vault-space', ''))),
        ''
      );
    EXCEPTION WHEN OTHERS THEN
      v_header_mode := NULL;
    END;
  END IF;

  v_mode := COALESCE(v_jwt_mode, v_header_mode, 'guest');
  IF v_mode NOT IN ('master', 'guest', 'duress') THEN
    RETURN 'guest';
  END IF;
  RETURN v_mode;
END;
$$;

-- DR-01: Cabut seluruh hak dari PUBLIC, anon, authenticated lalu beri hak minimal seperlunya
REVOKE ALL ON TABLE public.whats_new_releases FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.whats_new_cards FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.whats_new_effective_mode() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_whats_new_feed(text) FROM PUBLIC, anon, authenticated;

-- Tabel katalog: authenticated hanya mendapat SELECT/INSERT/UPDATE/DELETE sesuai RLS
-- (non-admin diblokir oleh policy tulis is_admin = true; TRUNCATE/REFERENCES/TRIGGER tetap dicabut)
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.whats_new_releases TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.whats_new_cards TO authenticated;

GRANT ALL ON TABLE public.whats_new_releases TO service_role;
GRANT ALL ON TABLE public.whats_new_cards TO service_role;

GRANT EXECUTE ON FUNCTION public.whats_new_effective_mode() TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_whats_new_feed(text) TO authenticated, service_role;
