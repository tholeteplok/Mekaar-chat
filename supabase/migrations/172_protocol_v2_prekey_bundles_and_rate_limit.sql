-- ==============================================================================
-- Migration 172: Protokol v2 (Fase 2A) — Prekey Bundles, OPK Pool & Rate Limit
-- (Direlokasi dari 166 agar berada sesudah migrasi 170–171 yang sudah live.)
--
-- Mencakup:
-- 1. public.v2_identity_bundles (identitas X25519, Ed25519, ML-KEM-768 pq_pk,
--    device_epoch, bundle_serial anti-rollback, device_id, bundle_signature).
-- 2. public.v2_one_time_prekeys (pool 'olm_otk' & 'pq_opk', maks 100 aktif/jenis,
--    signature per-OTK oleh IK_Ed25519, klaim atomik FOR UPDATE SKIP LOCKED
--    khusus device_id aktif, nol akses langsung klien).
-- 3. public.v2_prekey_claim_rate_limits (maks 10 klaim per 10 menit per
--    pasangan (caller_id, target_id) — mencegah prekey exhaustion).
-- 4. Helper relasi can_access_v2_peer_bundle (F-4: kontak non-blokir,
--    sesama peserta aktif room, atau chat_requests pending/accepted).
-- 4. RPC SECURITY DEFINER:
--    - publish_v2_prekey_bundle(...)
--    - claim_v2_prekey_bundle(p_target_profile_id UUID)
--    - get_my_v2_prekey_counts()
-- ==============================================================================

BEGIN;

-- ── 1. Tabel v2_identity_bundles ───────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.v2_identity_bundles (
  profile_id UUID PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  device_id TEXT NOT NULL,
  device_epoch BIGINT NOT NULL DEFAULT 1,
  bundle_version INT NOT NULL DEFAULT 2 CHECK (bundle_version >= 2),
  bundle_serial BIGINT NOT NULL CHECK (bundle_serial >= 1),
  identity_x25519 TEXT NOT NULL,
  identity_ed25519 TEXT NOT NULL,
  pq_pk TEXT NOT NULL,
  bundle_signature TEXT NOT NULL,
  olm_fallback_key_id TEXT NOT NULL DEFAULT '',
  olm_fallback_public_key TEXT NOT NULL DEFAULT '',
  olm_fallback_signature TEXT NOT NULL DEFAULT '',
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE public.v2_identity_bundles
  ADD COLUMN IF NOT EXISTS olm_fallback_key_id TEXT NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS olm_fallback_public_key TEXT NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS olm_fallback_signature TEXT NOT NULL DEFAULT '';

-- Helper relasi F-4: hanya diri sendiri, kontak non-blokir, sesama peserta aktif
-- room, atau permintaan obrolan aktif (pending/accepted) yang boleh membaca atau
-- mengklaim bundle v2 target. Blokir dua arah di user_blocks selalu menolak.
CREATE OR REPLACE FUNCTION public.can_access_v2_peer_bundle(
  p_caller_id UUID,
  p_target_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_caller_id IS NULL OR p_target_id IS NULL THEN
    RETURN FALSE;
  END IF;

  IF p_caller_id = p_target_id THEN
    RETURN TRUE;
  END IF;

  -- Blokir dua arah selalu menolak akses bundle
  IF EXISTS (
    SELECT 1 FROM public.user_blocks ub
    WHERE (ub.blocker_id = p_caller_id AND ub.blocked_id = p_target_id)
       OR (ub.blocker_id = p_target_id AND ub.blocked_id = p_caller_id)
  ) THEN
    RETURN FALSE;
  END IF;

  -- 1. Relasi kontak
  IF EXISTS (
    SELECT 1 FROM public.user_contacts uc
    WHERE (uc.user_id = p_caller_id AND uc.contact_user_id = p_target_id)
       OR (uc.user_id = p_target_id AND uc.contact_user_id = p_caller_id)
  ) THEN
    RETURN TRUE;
  END IF;

  -- 2. Sesama peserta aktif pada minimal satu room (1:1, guardian, atau grup)
  IF EXISTS (
    SELECT 1
    FROM public.room_participants rp_a
    JOIN public.room_participants rp_b
      ON rp_b.room_id = rp_a.room_id
    WHERE rp_a.profile_id = p_caller_id
      AND rp_b.profile_id = p_target_id
      AND rp_a.deleted_at IS NULL
      AND rp_b.deleted_at IS NULL
  ) THEN
    RETURN TRUE;
  END IF;

  -- 3. Permintaan obrolan aktif (pending/accepted) agar pengirim undangan bisa memulai sesi pertama
  IF EXISTS (
    SELECT 1 FROM public.chat_requests cr
    WHERE cr.status IN ('pending', 'accepted')
      AND (
        (cr.sender_id = p_caller_id AND cr.receiver_id = p_target_id)
        OR (cr.sender_id = p_target_id AND cr.receiver_id = p_caller_id)
      )
  ) THEN
    RETURN TRUE;
  END IF;

  RETURN FALSE;
END;
$$;

REVOKE ALL ON FUNCTION public.can_access_v2_peer_bundle(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_access_v2_peer_bundle(UUID, UUID) TO authenticated;

ALTER TABLE public.v2_identity_bundles ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS v2_identity_bundles_select_auth ON public.v2_identity_bundles;
CREATE POLICY v2_identity_bundles_select_auth
  ON public.v2_identity_bundles
  FOR SELECT
  TO authenticated
  USING (public.can_access_v2_peer_bundle(auth.uid(), profile_id));

-- Mutasi langsung dari klien ditolak (hanya melalui RPC SECURITY DEFINER).
REVOKE INSERT, UPDATE, DELETE ON TABLE public.v2_identity_bundles FROM PUBLIC, anon, authenticated;

-- ── 2. Tabel v2_one_time_prekeys ───────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.v2_one_time_prekeys (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  device_id TEXT NOT NULL,
  key_kind TEXT NOT NULL CHECK (key_kind IN ('olm_otk', 'pq_opk')),
  key_id TEXT NOT NULL,
  public_key TEXT NOT NULL,
  signature TEXT NOT NULL DEFAULT '',
  consumed_at TIMESTAMPTZ,
  consumed_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (profile_id, device_id, key_kind, key_id)
);

CREATE INDEX IF NOT EXISTS idx_v2_otk_available
  ON public.v2_one_time_prekeys (profile_id, device_id, key_kind, created_at)
  WHERE consumed_at IS NULL;

ALTER TABLE public.v2_one_time_prekeys ENABLE ROW LEVEL SECURITY;
-- Nol akses langsung tabel dari klien (semua klaim/isi ulang via RPC SECURITY DEFINER).
REVOKE ALL ON TABLE public.v2_one_time_prekeys FROM PUBLIC, anon, authenticated;

-- ── 3. Tabel v2_prekey_claim_rate_limits ───────────────────────────────────
CREATE TABLE IF NOT EXISTS public.v2_prekey_claim_rate_limits (
  caller_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  target_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  window_started_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  claim_count INT NOT NULL DEFAULT 0,
  PRIMARY KEY (caller_id, target_id)
);

ALTER TABLE public.v2_prekey_claim_rate_limits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.v2_prekey_claim_rate_limits FROM PUBLIC, anon, authenticated;

-- ── 4. RPC publish_v2_prekey_bundle ────────────────────────────────────────
DROP FUNCTION IF EXISTS public.publish_v2_prekey_bundle(TEXT, BIGINT, BIGINT, TEXT, TEXT, TEXT, TEXT, JSONB, JSONB);
CREATE OR REPLACE FUNCTION public.publish_v2_prekey_bundle(
  p_device_id TEXT,
  p_device_epoch BIGINT,
  p_bundle_serial BIGINT,
  p_identity_x25519 TEXT,
  p_identity_ed25519 TEXT,
  p_pq_pk TEXT,
  p_bundle_signature TEXT,
  p_olm_otks JSONB DEFAULT '[]'::jsonb,
  p_pq_opks JSONB DEFAULT '[]'::jsonb,
  p_olm_fallback JSONB DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_existing_epoch BIGINT;
  v_existing_serial BIGINT;
  v_item JSONB;
  v_fb_key_id TEXT := '';
  v_fb_pub TEXT := '';
  v_fb_sig TEXT := '';
  v_olm_count INT;
  v_pq_count INT;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Tidak terotentikasi' USING ERRCODE = '42501';
  END IF;

  IF p_device_id IS NULL OR btrim(p_device_id) = '' THEN
    RAISE EXCEPTION 'device_id wajib diisi' USING ERRCODE = '22023';
  END IF;

  IF COALESCE(p_device_epoch, 0) < 1 THEN
    RAISE EXCEPTION 'device_epoch tidak valid' USING ERRCODE = '22023';
  END IF;

  IF COALESCE(p_bundle_serial, 0) < 1 THEN
    RAISE EXCEPTION 'bundle_serial minimal 1' USING ERRCODE = '22023';
  END IF;

  IF COALESCE(btrim(p_identity_x25519), '') = ''
     OR COALESCE(btrim(p_identity_ed25519), '') = ''
     OR COALESCE(btrim(p_pq_pk), '') = ''
     OR COALESCE(btrim(p_bundle_signature), '') = '' THEN
    RAISE EXCEPTION 'Field kunci identitas, pq_pk, dan signature wajib diisi' USING ERRCODE = '22023';
  END IF;

  -- Anti-rollback pasangan leksikografis (device_epoch, bundle_serial) (Blind Spot #1)
  SELECT device_epoch, bundle_serial
  INTO v_existing_epoch, v_existing_serial
  FROM public.v2_identity_bundles
  WHERE profile_id = v_user_id
  FOR UPDATE;

  IF v_existing_serial IS NOT NULL THEN
    IF p_device_epoch < v_existing_epoch
       OR (p_device_epoch = v_existing_epoch AND p_bundle_serial < v_existing_serial) THEN
      RAISE EXCEPTION 'Rollback bundle ditolak (epoch=%, serial=%) < (%, %)',
        p_device_epoch, p_bundle_serial, v_existing_epoch, v_existing_serial
        USING ERRCODE = '42501';
    END IF;
  END IF;

  -- Bersihkan OTK tak terpakai milik perangkat lama bila berganti device_id (Blind Spot #2)
  DELETE FROM public.v2_one_time_prekeys
  WHERE profile_id = v_user_id
    AND device_id <> p_device_id
    AND consumed_at IS NULL;

  -- Ekstrak *last-resort fallback key* Olm bila disediakan dan bertanda tangan (2A)
  IF p_olm_fallback IS NOT NULL
     AND jsonb_typeof(p_olm_fallback) = 'object'
     AND COALESCE(btrim(p_olm_fallback->>'key_id'), '') <> ''
     AND COALESCE(btrim(p_olm_fallback->>'public_key'), '') <> ''
     AND COALESCE(btrim(p_olm_fallback->>'signature'), '') <> '' THEN
    v_fb_key_id := btrim(p_olm_fallback->>'key_id');
    v_fb_pub := btrim(p_olm_fallback->>'public_key');
    v_fb_sig := btrim(p_olm_fallback->>'signature');
  END IF;

  INSERT INTO public.v2_identity_bundles (
    profile_id,
    device_id,
    device_epoch,
    bundle_version,
    bundle_serial,
    identity_x25519,
    identity_ed25519,
    pq_pk,
    bundle_signature,
    olm_fallback_key_id,
    olm_fallback_public_key,
    olm_fallback_signature,
    updated_at
  )
  VALUES (
    v_user_id,
    p_device_id,
    p_device_epoch,
    2,
    p_bundle_serial,
    p_identity_x25519,
    p_identity_ed25519,
    p_pq_pk,
    p_bundle_signature,
    v_fb_key_id,
    v_fb_pub,
    v_fb_sig,
    NOW()
  )
  ON CONFLICT (profile_id) DO UPDATE SET
    device_id = EXCLUDED.device_id,
    device_epoch = EXCLUDED.device_epoch,
    bundle_version = EXCLUDED.bundle_version,
    bundle_serial = EXCLUDED.bundle_serial,
    identity_x25519 = EXCLUDED.identity_x25519,
    identity_ed25519 = EXCLUDED.identity_ed25519,
    pq_pk = EXCLUDED.pq_pk,
    bundle_signature = EXCLUDED.bundle_signature,
    olm_fallback_key_id = CASE
      WHEN v_fb_key_id <> '' THEN v_fb_key_id
      WHEN v2_identity_bundles.device_id <> EXCLUDED.device_id THEN ''
      ELSE v2_identity_bundles.olm_fallback_key_id
    END,
    olm_fallback_public_key = CASE
      WHEN v_fb_pub <> '' THEN v_fb_pub
      WHEN v2_identity_bundles.device_id <> EXCLUDED.device_id THEN ''
      ELSE v2_identity_bundles.olm_fallback_public_key
    END,
    olm_fallback_signature = CASE
      WHEN v_fb_sig <> '' THEN v_fb_sig
      WHEN v2_identity_bundles.device_id <> EXCLUDED.device_id THEN ''
      ELSE v2_identity_bundles.olm_fallback_signature
    END,
    updated_at = NOW();

  -- Masukkan Olm OTKs (maks 100 aktif per device_id, wajib signature F-1)
  IF p_olm_otks IS NOT NULL AND jsonb_typeof(p_olm_otks) = 'array' THEN
    FOR v_item IN SELECT * FROM jsonb_array_elements(p_olm_otks) LOOP
      IF COALESCE(btrim(v_item->>'key_id'), '') <> ''
         AND COALESCE(btrim(v_item->>'public_key'), '') <> ''
         AND COALESCE(btrim(v_item->>'signature'), '') <> '' THEN
        INSERT INTO public.v2_one_time_prekeys (
          profile_id, device_id, key_kind, key_id, public_key, signature
        )
        VALUES (
          v_user_id, p_device_id, 'olm_otk',
          v_item->>'key_id', v_item->>'public_key', v_item->>'signature'
        )
        ON CONFLICT (profile_id, device_id, key_kind, key_id) DO NOTHING;
      END IF;
    END LOOP;
  END IF;

  -- Masukkan PQ OPKs (maks 100 aktif per device_id)
  IF p_pq_opks IS NOT NULL AND jsonb_typeof(p_pq_opks) = 'array' THEN
    FOR v_item IN SELECT * FROM jsonb_array_elements(p_pq_opks) LOOP
      IF COALESCE(btrim(v_item->>'key_id'), '') <> ''
         AND COALESCE(btrim(v_item->>'public_key'), '') <> '' THEN
        INSERT INTO public.v2_one_time_prekeys (
          profile_id, device_id, key_kind, key_id, public_key, signature
        )
        VALUES (
          v_user_id, p_device_id, 'pq_opk',
          v_item->>'key_id', v_item->>'public_key',
          COALESCE(v_item->>'signature', '')
        )
        ON CONFLICT (profile_id, device_id, key_kind, key_id) DO NOTHING;
      END IF;
    END LOOP;
  END IF;

  SELECT COUNT(*)::INT INTO v_olm_count
  FROM public.v2_one_time_prekeys
  WHERE profile_id = v_user_id
    AND device_id = p_device_id
    AND key_kind = 'olm_otk'
    AND consumed_at IS NULL;

  SELECT COUNT(*)::INT INTO v_pq_count
  FROM public.v2_one_time_prekeys
  WHERE profile_id = v_user_id
    AND device_id = p_device_id
    AND key_kind = 'pq_opk'
    AND consumed_at IS NULL;

  IF v_olm_count > 100 OR v_pq_count > 100 THEN
    RAISE EXCEPTION 'Batas maksimal 100 one-time prekey aktif per jenis terlampaui (olm=%, pq=%)',
      v_olm_count, v_pq_count
      USING ERRCODE = '22023';
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'bundle_serial', p_bundle_serial,
    'olm_otk_count', v_olm_count,
    'pq_opk_count', v_pq_count
  );
END;
$$;

REVOKE ALL ON FUNCTION public.publish_v2_prekey_bundle(TEXT, BIGINT, BIGINT, TEXT, TEXT, TEXT, TEXT, JSONB, JSONB, JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.publish_v2_prekey_bundle(TEXT, BIGINT, BIGINT, TEXT, TEXT, TEXT, TEXT, JSONB, JSONB, JSONB) TO authenticated;

-- ── 5. RPC claim_v2_prekey_bundle (maks 10 klaim per 10 menit) ─────────────
CREATE OR REPLACE FUNCTION public.claim_v2_prekey_bundle(p_target_profile_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
  v_now TIMESTAMPTZ := NOW();
  v_rl public.v2_prekey_claim_rate_limits%ROWTYPE;
  v_bundle public.v2_identity_bundles%ROWTYPE;
  v_olm_id UUID;
  v_olm_key_id TEXT;
  v_olm_pub TEXT;
  v_olm_sig TEXT;
  v_pq_id UUID;
  v_pq_key_id TEXT;
  v_pq_pub TEXT;
  v_pq_sig TEXT;
  v_rem_olm INT;
  v_rem_pq INT;
BEGIN
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Tidak terotentikasi' USING ERRCODE = '42501';
  END IF;

  IF p_target_profile_id IS NULL THEN
    RAISE EXCEPTION 'target_profile_id wajib diisi' USING ERRCODE = '22023';
  END IF;

  -- Penegakan relasi F-4 (kontak non-blokir, peserta aktif room, atau chat_requests pending/accepted)
  IF NOT public.can_access_v2_peer_bundle(v_caller_id, p_target_profile_id) THEN
    RAISE EXCEPTION 'Tidak diizinkan mengklaim bundle v2 target tanpa relasi aktif'
      USING ERRCODE = '42501';
  END IF;

  -- Rate limit: maks 10 klaim per 10 menit per (caller_id, target_id).
  -- Sengaja dieksekusi SEBELUM pemilihan OTK maupun last-resort fallback agar
  -- klaim fallback tetap tunduk pada rate limit per pasangan.
  INSERT INTO public.v2_prekey_claim_rate_limits (
    caller_id, target_id, window_started_at, claim_count
  )
  VALUES (v_caller_id, p_target_profile_id, v_now, 0)
  ON CONFLICT (caller_id, target_id) DO NOTHING;

  SELECT * INTO v_rl
  FROM public.v2_prekey_claim_rate_limits
  WHERE caller_id = v_caller_id AND target_id = p_target_profile_id
  FOR UPDATE;

  IF v_rl.window_started_at + INTERVAL '10 minutes' <= v_now THEN
    UPDATE public.v2_prekey_claim_rate_limits
    SET window_started_at = v_now, claim_count = 1
    WHERE caller_id = v_caller_id AND target_id = p_target_profile_id;
  ELSE
    IF v_rl.claim_count >= 10 THEN
      RAISE EXCEPTION 'Rate limit klaim prekey terlampaui (maks 10 per 10 menit)'
        USING ERRCODE = '42501';
    END IF;
    UPDATE public.v2_prekey_claim_rate_limits
    SET claim_count = v_rl.claim_count + 1
    WHERE caller_id = v_caller_id AND target_id = p_target_profile_id;
  END IF;

  SELECT * INTO v_bundle
  FROM public.v2_identity_bundles
  WHERE profile_id = p_target_profile_id;

  IF v_bundle.profile_id IS NULL THEN
    RAISE EXCEPTION 'Bundle v2 target tidak ditemukan' USING ERRCODE = 'P0002';
  END IF;

  -- Klaim atomik 1 Olm OTK milik device_id aktif (Blind Spot #2)
  SELECT id, key_id, public_key, signature
  INTO v_olm_id, v_olm_key_id, v_olm_pub, v_olm_sig
  FROM public.v2_one_time_prekeys
  WHERE profile_id = p_target_profile_id
    AND device_id = v_bundle.device_id
    AND key_kind = 'olm_otk'
    AND consumed_at IS NULL
  ORDER BY created_at ASC
  FOR UPDATE SKIP LOCKED
  LIMIT 1;

  IF v_olm_id IS NOT NULL THEN
    UPDATE public.v2_one_time_prekeys
    SET consumed_at = v_now, consumed_by = v_caller_id
    WHERE id = v_olm_id;
  END IF;

  -- Klaim atomik 1 PQ OPK milik device_id aktif (opsional bila tersedia)
  SELECT id, key_id, public_key, signature
  INTO v_pq_id, v_pq_key_id, v_pq_pub, v_pq_sig
  FROM public.v2_one_time_prekeys
  WHERE profile_id = p_target_profile_id
    AND device_id = v_bundle.device_id
    AND key_kind = 'pq_opk'
    AND consumed_at IS NULL
  ORDER BY created_at ASC
  FOR UPDATE SKIP LOCKED
  LIMIT 1;

  IF v_pq_id IS NOT NULL THEN
    UPDATE public.v2_one_time_prekeys
    SET consumed_at = v_now, consumed_by = v_caller_id
    WHERE id = v_pq_id;
  END IF;

  SELECT COUNT(*)::INT INTO v_rem_olm
  FROM public.v2_one_time_prekeys
  WHERE profile_id = p_target_profile_id
    AND device_id = v_bundle.device_id
    AND key_kind = 'olm_otk'
    AND consumed_at IS NULL;

  SELECT COUNT(*)::INT INTO v_rem_pq
  FROM public.v2_one_time_prekeys
  WHERE profile_id = p_target_profile_id
    AND device_id = v_bundle.device_id
    AND key_kind = 'pq_opk'
    AND consumed_at IS NULL;

  RETURN jsonb_build_object(
    'profile_id', v_bundle.profile_id,
    'device_id', v_bundle.device_id,
    'device_epoch', v_bundle.device_epoch,
    'bundle_version', v_bundle.bundle_version,
    'bundle_serial', v_bundle.bundle_serial,
    'identity_x25519', v_bundle.identity_x25519,
    'identity_ed25519', v_bundle.identity_ed25519,
    'pq_pk', v_bundle.pq_pk,
    'bundle_signature', v_bundle.bundle_signature,
    'olm_otk', CASE
      WHEN v_olm_id IS NOT NULL THEN jsonb_build_object(
        'key_id', v_olm_key_id,
        'public_key', v_olm_pub,
        'signature', v_olm_sig,
        'is_fallback', false
      )
      WHEN COALESCE(v_bundle.olm_fallback_key_id, '') <> ''
       AND COALESCE(v_bundle.olm_fallback_public_key, '') <> ''
       AND COALESCE(v_bundle.olm_fallback_signature, '') <> '' THEN jsonb_build_object(
        'key_id', v_bundle.olm_fallback_key_id,
        'public_key', v_bundle.olm_fallback_public_key,
        'signature', v_bundle.olm_fallback_signature,
        'is_fallback', true
      )
      ELSE NULL
    END,
    'used_fallback', (
      v_olm_id IS NULL
      AND COALESCE(v_bundle.olm_fallback_key_id, '') <> ''
      AND COALESCE(v_bundle.olm_fallback_public_key, '') <> ''
      AND COALESCE(v_bundle.olm_fallback_signature, '') <> ''
    ),
    'pq_opk', CASE WHEN v_pq_id IS NOT NULL THEN jsonb_build_object('key_id', v_pq_key_id, 'public_key', v_pq_pub, 'signature', v_pq_sig) ELSE NULL END,
    'remaining_olm_otk_count', v_rem_olm,
    'remaining_pq_opk_count', v_rem_pq
  );
END;
$$;

REVOKE ALL ON FUNCTION public.claim_v2_prekey_bundle(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.claim_v2_prekey_bundle(UUID) TO authenticated;

-- ── 6. RPC get_my_v2_prekey_counts ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.get_my_v2_prekey_counts()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_olm_count INT;
  v_pq_count INT;
  v_bundle public.v2_identity_bundles%ROWTYPE;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Tidak terotentikasi' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_bundle
  FROM public.v2_identity_bundles
  WHERE profile_id = v_user_id;

  SELECT COUNT(*)::INT INTO v_olm_count
  FROM public.v2_one_time_prekeys
  WHERE profile_id = v_user_id
    AND (v_bundle.device_id IS NULL OR device_id = v_bundle.device_id)
    AND key_kind = 'olm_otk'
    AND consumed_at IS NULL;

  SELECT COUNT(*)::INT INTO v_pq_count
  FROM public.v2_one_time_prekeys
  WHERE profile_id = v_user_id
    AND (v_bundle.device_id IS NULL OR device_id = v_bundle.device_id)
    AND key_kind = 'pq_opk'
    AND consumed_at IS NULL;

  RETURN jsonb_build_object(
    'olm_otk_count', v_olm_count,
    'pq_opk_count', v_pq_count,
    'bundle_serial', v_bundle.bundle_serial,
    'device_id', v_bundle.device_id,
    'device_epoch', v_bundle.device_epoch,
    'has_olm_fallback', (COALESCE(v_bundle.olm_fallback_public_key, '') <> '')
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_my_v2_prekey_counts() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_my_v2_prekey_counts() TO authenticated;

COMMIT;
