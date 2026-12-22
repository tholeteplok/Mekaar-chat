-- ==============================================================================
-- Migration 173: Protokol v2 (Fase 2B) — Single-Active-Device (device_epoch)
-- (Direlokasi dari 167 agar berada sesudah migrasi 170–171 yang sudah live.)
--
-- Keputusan terkunci D-9 A: satu perangkat aktif per akun pada Protokol v2.
-- Mencakup:
-- 1. Kolom device_epoch, is_active, revoked_at pada public.user_devices.
-- 2. Kolom active_device_id, active_device_epoch pada public.profiles.
-- 3. Helper assert_active_v2_device(p_user_id, p_device_id, p_device_epoch).
-- 4. Pembaruan register_device(...) dengan tanda tangan 5 parameter LAMA
--    (kompatibilitas penuh v2.16.0) + RPC baru register_device_v2(...).
-- 5. Pengikatan assert_active_v2_device ke publish_v2_prekey_bundle(...).
-- ==============================================================================

BEGIN;

-- ── 1. Kolom single-active-device pada user_devices & profiles ─────────────
ALTER TABLE public.user_devices
  ADD COLUMN IF NOT EXISTS device_epoch BIGINT NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS is_active BOOLEAN NOT NULL DEFAULT TRUE,
  ADD COLUMN IF NOT EXISTS protocol_v2_active BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS revoked_at TIMESTAMPTZ;

CREATE INDEX IF NOT EXISTS idx_user_devices_profile_active
  ON public.user_devices (profile_id, is_active)
  WHERE is_active = TRUE;

ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS active_device_id TEXT,
  ADD COLUMN IF NOT EXISTS active_device_epoch BIGINT NOT NULL DEFAULT 1;

-- ── 2. Helper assert_active_v2_device (internal server only) ───────────────
CREATE OR REPLACE FUNCTION public.assert_active_v2_device(
  p_user_id UUID,
  p_device_id TEXT,
  p_device_epoch BIGINT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_active_device_id TEXT;
  v_active_epoch BIGINT;
BEGIN
  SELECT active_device_id, COALESCE(active_device_epoch, 1)
  INTO v_active_device_id, v_active_epoch
  FROM public.profiles
  WHERE id = p_user_id;

  IF v_active_device_id IS NOT NULL
     AND (v_active_device_id <> p_device_id OR p_device_epoch <> v_active_epoch) THEN
    RAISE EXCEPTION 'Perangkat tidak aktif atau device_epoch basi (aktif: %/%, diterima: %/%)',
      v_active_device_id, v_active_epoch, p_device_id, p_device_epoch
      USING ERRCODE = '42501';
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.assert_active_v2_device(UUID, TEXT, BIGINT) FROM PUBLIC, anon, authenticated;

-- ── 3. RPC internal registrasi + auto-revoke perangkat lama ────────────────
CREATE OR REPLACE FUNCTION public.register_device_v2(
  p_device_id TEXT,
  p_fcm_token TEXT DEFAULT NULL,
  p_device_label TEXT DEFAULT NULL,
  p_platform TEXT DEFAULT 'unknown',
  p_app_version TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_prev_device TEXT;
  v_prev_epoch BIGINT;
  v_epoch BIGINT;
  v_revoked_count INT := 0;
  v_id UUID;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Tidak terotentikasi' USING ERRCODE = '42501';
  END IF;

  IF p_device_id IS NULL OR btrim(p_device_id) = '' THEN
    RAISE EXCEPTION 'device_id wajib diisi' USING ERRCODE = '22023';
  END IF;

  -- Kunci baris profil untuk serialisasi kenaikan device_epoch
  SELECT active_device_id, COALESCE(active_device_epoch, 1)
  INTO v_prev_device, v_prev_epoch
  FROM public.profiles
  WHERE id = v_user_id
  FOR UPDATE;

  IF v_prev_device IS DISTINCT FROM p_device_id THEN
    v_epoch := CASE
      WHEN v_prev_device IS NULL THEN COALESCE(v_prev_epoch, 1)
      ELSE COALESCE(v_prev_epoch, 1) + 1
    END;

    -- Auto-revoke seluruh perangkat lama milik pengguna ini
    UPDATE public.user_devices
    SET is_active = FALSE,
        protocol_v2_active = FALSE,
        revoked_at = NOW(),
        fcm_token = NULL
    WHERE profile_id = v_user_id
      AND device_id <> p_device_id
      AND is_active = TRUE;

    GET DIAGNOSTICS v_revoked_count = ROW_COUNT;

    -- Bersihkan OTK tak terpakai milik perangkat lama (Blind Spot #2)
    DELETE FROM public.v2_one_time_prekeys
    WHERE profile_id = v_user_id
      AND device_id <> p_device_id
      AND consumed_at IS NULL;

    UPDATE public.profiles
    SET active_device_id = p_device_id,
        active_device_epoch = v_epoch
    WHERE id = v_user_id;
  ELSE
    v_epoch := COALESCE(v_prev_epoch, 1);
  END IF;

  -- Deduplikasi FCM token yang sama agar tidak menggandakan push
  IF p_fcm_token IS NOT NULL AND p_fcm_token <> '' THEN
    DELETE FROM public.user_devices
    WHERE profile_id = v_user_id
      AND fcm_token = p_fcm_token
      AND device_id <> p_device_id;
  END IF;

  INSERT INTO public.user_devices (
    profile_id, device_id, fcm_token, device_label, platform, app_version,
    device_epoch, is_active, revoked_at, last_seen_at
  )
  VALUES (
    v_user_id, p_device_id, p_fcm_token, p_device_label, p_platform, p_app_version,
    v_epoch, TRUE, NULL, NOW()
  )
  ON CONFLICT (profile_id, device_id) DO UPDATE SET
    fcm_token = COALESCE(EXCLUDED.fcm_token, user_devices.fcm_token),
    device_label = COALESCE(EXCLUDED.device_label, user_devices.device_label),
    platform = EXCLUDED.platform,
    app_version = COALESCE(EXCLUDED.app_version, user_devices.app_version),
    device_epoch = EXCLUDED.device_epoch,
    is_active = TRUE,
    revoked_at = NULL,
    last_seen_at = NOW()
  RETURNING id INTO v_id;

  -- Backward compat: update profiles.fcm_token
  IF p_fcm_token IS NOT NULL AND p_fcm_token <> '' THEN
    UPDATE public.profiles
    SET fcm_token = p_fcm_token, fcm_token_updated_at = NOW()
    WHERE id = v_user_id;
  END IF;

  RETURN jsonb_build_object(
    'id', v_id,
    'device_id', p_device_id,
    'device_epoch', v_epoch,
    'revoked_count', v_revoked_count
  );
END;
$$;

REVOKE ALL ON FUNCTION public.register_device_v2(TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.register_device_v2(TEXT, TEXT, TEXT, TEXT, TEXT) TO authenticated;

-- ── 4. Wrapper register_device (tanda tangan 5 parameter v2.16.0 utuh) ─────
CREATE OR REPLACE FUNCTION public.register_device(
  p_device_id TEXT,
  p_fcm_token TEXT DEFAULT NULL,
  p_device_label TEXT DEFAULT NULL,
  p_platform TEXT DEFAULT 'unknown',
  p_app_version TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_res JSONB;
BEGIN
  v_res := public.register_device_v2(
    p_device_id, p_fcm_token, p_device_label, p_platform, p_app_version
  );
  -- Klien v1 memanggil register_device (wrapper lama): tandai protocol_v2_active = FALSE
  -- agar downgrade APK v2->v1 tidak meninggalkan bundle v2 aktif palsu (Blind Spot #3).
  UPDATE public.user_devices
  SET protocol_v2_active = FALSE
  WHERE profile_id = auth.uid()
    AND device_id = p_device_id;
  RETURN (v_res->>'id')::UUID;
END;
$$;

REVOKE ALL ON FUNCTION public.register_device(TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.register_device(TEXT, TEXT, TEXT, TEXT, TEXT) TO authenticated;

-- ── 5. Ikat assert_active_v2_device ke publish_v2_prekey_bundle ────────────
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

  -- Penegakan single-active-device: tolak perangkat lama / device_epoch basi
  PERFORM public.assert_active_v2_device(v_user_id, p_device_id, p_device_epoch);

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
    profile_id, device_id, device_epoch, bundle_version, bundle_serial,
    identity_x25519, identity_ed25519, pq_pk, bundle_signature,
    olm_fallback_key_id, olm_fallback_public_key, olm_fallback_signature, updated_at
  )
  VALUES (
    v_user_id, p_device_id, p_device_epoch, 2, p_bundle_serial,
    p_identity_x25519, p_identity_ed25519, p_pq_pk, p_bundle_signature,
    v_fb_key_id, v_fb_pub, v_fb_sig, NOW()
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

  -- Tandai perangkat aktif ini mendukung Protokol v2 (Blind Spot #3)
  UPDATE public.user_devices
  SET protocol_v2_active = TRUE
  WHERE profile_id = v_user_id
    AND device_id = p_device_id
    AND is_active = TRUE;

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

COMMIT;
