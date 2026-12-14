-- Migrasi 158: Perketat default mode ke 'guest', terapkan Rekomendasi B pada
-- `get_whats_new_feed`, dan lengkapi REVOKE/GRANT pola DR-01.
--
-- Catatan arsitektur yang jujur:
-- Penyaringan mode ('master' / 'guest' / 'duress') lewat `whats_new_effective_mode()`
-- maupun parameter `p_mode` pada `get_whats_new_feed(p_mode)` adalah PENYARING TAMPILAN,
-- bukan batas keamanan kriptografis/otorisasi terpisah. Batas keamanan kerasnya adalah:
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

-- Rekomendasi B:
-- `get_whats_new_feed` mempercayai `p_mode` ('master' / 'guest') sebagai penyaring
-- tampilan (default 'guest' bila NULL/kosong/tak dikenal), sedangkan `v_eff_mode`
-- hanya memblokir 'duress'. Dengan demikian pemanggilan klien `get_whats_new_feed('master')`
-- tanpa header khusus tetap menerima kartu `master_only`, sementara kueri tabel
-- langsung tanpa header tetap tersaring ke `audience = 'all'` oleh RLS.
DROP FUNCTION IF EXISTS public.get_whats_new_feed(text);
CREATE FUNCTION public.get_whats_new_feed(p_mode text DEFAULT 'guest')
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_req_mode text;
  v_eff_mode text;
  v_release public.whats_new_releases%ROWTYPE;
  v_cards jsonb;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;

  v_req_mode := lower(trim(COALESCE(p_mode, 'guest')));
  IF v_req_mode NOT IN ('master', 'guest', 'duress') THEN
    v_req_mode := 'guest';
  END IF;

  v_eff_mode := public.whats_new_effective_mode();
  IF v_req_mode = 'duress' OR v_eff_mode = 'duress' THEN
    RETURN jsonb_build_object('release', NULL, 'cards', '[]'::jsonb);
  END IF;

  SELECT *
  INTO v_release
  FROM public.whats_new_releases r
  WHERE r.is_active = true
  ORDER BY r.published_at DESC
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('release', NULL, 'cards', '[]'::jsonb);
  END IF;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'id', c.id,
        'release_id', c.release_id,
        'sort_order', c.sort_order,
        'audience', c.audience,
        'media_type', c.media_type,
        'media_url', c.media_url,
        'sha256', c.sha256,
        'bytes', c.bytes,
        'caption_id', c.caption_id,
        'caption_en', c.caption_en
      )
      ORDER BY c.sort_order ASC
    ),
    '[]'::jsonb
  )
  INTO v_cards
  FROM public.whats_new_cards c
  WHERE c.release_id = v_release.id
    AND (v_req_mode = 'master' OR c.audience = 'all');

  RETURN jsonb_build_object(
    'release', jsonb_build_object(
      'id', v_release.id,
      'version', v_release.version,
      'title_id', v_release.title_id,
      'title_en', v_release.title_en,
      'published_at', v_release.published_at,
      'github_url', v_release.github_url,
      'is_active', v_release.is_active
    ),
    'cards', v_cards
  );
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
