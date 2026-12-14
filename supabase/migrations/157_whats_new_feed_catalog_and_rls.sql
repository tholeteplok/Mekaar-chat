-- Migrasi 157: Katalog Feed "Apa yang Baru" (whats_new_releases + whats_new_cards)
-- beserta RLS fail-closed per mode (master / guest / duress) & otorisasi tulis admin/service.

CREATE TABLE IF NOT EXISTS public.whats_new_releases (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  version text NOT NULL UNIQUE,
  title_id text NOT NULL,
  title_en text NOT NULL,
  published_at timestamptz NOT NULL DEFAULT now(),
  github_url text NOT NULL CHECK (github_url ~ '^https://'),
  is_active boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.whats_new_cards (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  release_id uuid NOT NULL REFERENCES public.whats_new_releases(id) ON DELETE CASCADE,
  sort_order integer NOT NULL CHECK (sort_order >= 0),
  audience text NOT NULL CHECK (audience IN ('all', 'master_only')),
  media_type text NOT NULL CHECK (media_type IN ('image', 'lottie', 'video')),
  media_url text NOT NULL CHECK (media_url ~ '^https://media\.rhytmu\.space/.+'),
  sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
  bytes bigint NOT NULL CHECK (bytes > 0),
  caption_id text NOT NULL,
  caption_en text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (release_id, sort_order)
);

CREATE INDEX IF NOT EXISTS idx_whats_new_releases_active_published
  ON public.whats_new_releases (is_active, published_at DESC);

CREATE INDEX IF NOT EXISTS idx_whats_new_cards_release_order
  ON public.whats_new_cards (release_id, sort_order);

-- Helper mode efektif untuk menyaring master_only & memblokir duress di level RLS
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

  v_mode := COALESCE(v_jwt_mode, v_header_mode, 'master');
  IF v_mode NOT IN ('master', 'guest', 'duress') THEN
    RETURN 'guest';
  END IF;
  RETURN v_mode;
END;
$$;

REVOKE ALL ON FUNCTION public.whats_new_effective_mode() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.whats_new_effective_mode() TO authenticated, service_role;

ALTER TABLE public.whats_new_releases ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.whats_new_cards ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.whats_new_releases FROM PUBLIC, anon;
REVOKE ALL ON TABLE public.whats_new_cards FROM PUBLIC, anon;

GRANT SELECT ON TABLE public.whats_new_releases TO authenticated;
GRANT SELECT ON TABLE public.whats_new_cards TO authenticated;

GRANT ALL ON TABLE public.whats_new_releases TO service_role;
GRANT ALL ON TABLE public.whats_new_cards TO service_role;

DROP POLICY IF EXISTS "whats_new_releases_select_authenticated" ON public.whats_new_releases;
CREATE POLICY "whats_new_releases_select_authenticated"
  ON public.whats_new_releases
  FOR SELECT
  TO authenticated
  USING (
    (
      is_active = true
      AND public.whats_new_effective_mode() <> 'duress'
    )
    OR EXISTS (
      SELECT 1
      FROM public.profiles p
      WHERE p.id = auth.uid()
        AND p.is_admin = true
    )
  );

DROP POLICY IF EXISTS "whats_new_releases_write_admin" ON public.whats_new_releases;
CREATE POLICY "whats_new_releases_write_admin"
  ON public.whats_new_releases
  FOR ALL
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.profiles p
      WHERE p.id = auth.uid()
        AND p.is_admin = true
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1
      FROM public.profiles p
      WHERE p.id = auth.uid()
        AND p.is_admin = true
    )
  );

DROP POLICY IF EXISTS "whats_new_cards_select_authenticated" ON public.whats_new_cards;
CREATE POLICY "whats_new_cards_select_authenticated"
  ON public.whats_new_cards
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.profiles p
      WHERE p.id = auth.uid()
        AND p.is_admin = true
    )
    OR (
      public.whats_new_effective_mode() <> 'duress'
      AND EXISTS (
        SELECT 1
        FROM public.whats_new_releases r
        WHERE r.id = release_id
          AND r.is_active = true
      )
      AND (
        audience = 'all'
        OR public.whats_new_effective_mode() = 'master'
      )
    )
  );

DROP POLICY IF EXISTS "whats_new_cards_write_admin" ON public.whats_new_cards;
CREATE POLICY "whats_new_cards_write_admin"
  ON public.whats_new_cards
  FOR ALL
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.profiles p
      WHERE p.id = auth.uid()
        AND p.is_admin = true
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1
      FROM public.profiles p
      WHERE p.id = auth.uid()
        AND p.is_admin = true
    )
  );

-- RPC katalog terfilter per mode (invoker -> tunduk penuh pada RLS)
CREATE OR REPLACE FUNCTION public.get_whats_new_feed(p_mode text DEFAULT 'master')
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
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

  v_req_mode := lower(trim(COALESCE(p_mode, 'master')));
  IF v_req_mode NOT IN ('master', 'guest', 'duress') THEN
    v_req_mode := 'guest';
  END IF;

  v_eff_mode := public.whats_new_effective_mode();
  IF v_req_mode = 'duress' OR v_eff_mode = 'duress' THEN
    RETURN jsonb_build_object('release', NULL, 'cards', '[]'::jsonb);
  END IF;

  IF v_eff_mode = 'guest' THEN
    v_req_mode := 'guest';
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

REVOKE ALL ON FUNCTION public.get_whats_new_feed(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_whats_new_feed(text) TO authenticated, service_role;
