-- ==============================================================================
-- Migration: 199_wave1_calls_devices_v2_rpcs_edge_rl_and_perf.sql
--
-- Gelombang 1 — Hardening backend, soft-revoke perangkat, RPC v2, rate limit
-- Edge berbasis DB, indeks performa, & get_user_inbox LATERAL.
--
-- Basis diff terhadap definisi live terakhir (hingga migrasi 198):
--   - public.calls RLS UPDATE: 88_add_calling_status_to_calls.sql
--   - public.guard_calls_monotonic_transition & transition_call_status: 129
--   - public.hide_all_room_calls: 98_hidden_calls_and_call_purge.sql
--   - public.revoke_device & list_my_devices: 72_user_devices_table.sql
--   - public.cleanup_my_duplicate_devices: 76_fix_device_deduplication.sql
--   - public.assert_active_v2_device & publish_v2_prekey_bundle: 173
--   - public.claim_v2_prekey_bundle: 172
--   - public.bump_group_epoch: 177
--   - public.upgrade_group_encryption_version: 119
--   - public.enforce_room_encryption_v2 & guard_messages_classification_immutable: 196
--   - public.get_user_inbox: 175
-- ==============================================================================

BEGIN;

-- ── 1. public.calls: RLS, Immutabilitas, Matriks Peran, Post-Terminal Freeze ─
-- Catatan: UPDATE langsung tetap diizinkan (dipakai tombol tolak notifikasi
-- klien live). Pembagian WITH CHECK per peran di migrasi 88 dicabut agar balapan
-- pasca-terminal idempoten (trigger membekukan NEW.status = OLD.status) tidak
-- memicu 42501; matriks peran penuh ditegakkan di trigger & RPC.
DROP POLICY IF EXISTS "Allow participants to update calls" ON public.calls;
CREATE POLICY "Allow participants to update calls"
  ON public.calls
  FOR UPDATE
  TO authenticated
  USING (
    (caller_id = auth.uid() OR receiver_id = auth.uid())
    AND public.is_user_active()
  )
  WITH CHECK (
    (caller_id = auth.uid() OR receiver_id = auth.uid())
    AND public.is_user_active()
  );

CREATE OR REPLACE FUNCTION public.guard_calls_insert_defaults()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role TEXT := COALESCE(auth.role(), '');
  v_uid UUID := auth.uid();
  v_is_privileged BOOLEAN := (
    v_role = 'service_role'
    OR (v_uid IS NULL AND session_user IN ('postgres', 'supabase_admin'))
  );
  v_now TIMESTAMPTZ := NOW();
BEGIN
  IF NOT v_is_privileged THEN
    IF v_uid IS NULL OR NOT public.is_user_active() THEN
      RAISE EXCEPTION 'Pengguna tidak aktif atau tidak terotentikasi.'
        USING ERRCODE = '42501';
    END IF;

    IF NEW.caller_id IS DISTINCT FROM v_uid THEN
      RAISE EXCEPTION 'caller_id wajib sama dengan pengguna yang login.'
        USING ERRCODE = '42501';
    END IF;

    IF NEW.status NOT IN ('calling', 'ringing') THEN
      RAISE EXCEPTION 'Status awal panggilan tidak sah: %.', NEW.status
        USING ERRCODE = '42501';
    END IF;

    NEW.created_at := v_now;
    NEW.updated_at := v_now;
    NEW.started_at := NULL;
    NEW.ended_at := NULL;
    NEW.duration_seconds := 0;
  ELSE
    NEW.created_at := COALESCE(NEW.created_at, v_now);
    NEW.updated_at := COALESCE(NEW.updated_at, v_now);
    NEW.duration_seconds := COALESCE(NEW.duration_seconds, 0);
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_calls_insert_defaults ON public.calls;
CREATE TRIGGER trg_guard_calls_insert_defaults
  BEFORE INSERT ON public.calls
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_calls_insert_defaults();

-- Konsolidasikan trigger immutabilitas ke guard_calls_monotonic_transition
-- (NULL-safe IS DISTINCT FROM pada 6 kolom immutable).
DROP TRIGGER IF EXISTS trg_check_call_update_immutability ON public.calls;

CREATE OR REPLACE FUNCTION public.guard_calls_monotonic_transition()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role TEXT := COALESCE(auth.role(), '');
  v_uid UUID := auth.uid();
  v_is_privileged BOOLEAN := (
    v_role = 'service_role'
    OR (v_uid IS NULL AND session_user IN ('postgres', 'supabase_admin'))
  );
  v_now TIMESTAMPTZ := NOW();
  v_max_clock TIMESTAMPTZ := v_now + INTERVAL '5 seconds';
  v_max_dur INTEGER := 0;
BEGIN
  -- 1. Immutabilitas kolom identitas panggilan (berlaku untuk semua jalur non-admin)
  IF NOT v_is_privileged THEN
    IF v_uid IS NULL OR NOT public.is_user_active() THEN
      RAISE EXCEPTION 'Pengguna tidak aktif atau tidak terotentikasi.'
        USING ERRCODE = '42501';
    END IF;

    IF v_uid IS DISTINCT FROM OLD.caller_id
       AND v_uid IS DISTINCT FROM OLD.receiver_id THEN
      RAISE EXCEPTION 'Akses ditolak: Anda bukan peserta panggilan ini.'
        USING ERRCODE = '42501';
    END IF;

    IF NEW.id IS DISTINCT FROM OLD.id
       OR NEW.caller_id IS DISTINCT FROM OLD.caller_id
       OR NEW.receiver_id IS DISTINCT FROM OLD.receiver_id
       OR NEW.room_id IS DISTINCT FROM OLD.room_id
       OR NEW.call_type IS DISTINCT FROM OLD.call_type
       OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
      RAISE EXCEPTION 'Kolom identitas panggilan tidak dapat diubah.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  -- 2. Post-terminal freeze WAJIB SEBELUM kalkulasi apa pun (seluruh kolom beku, idempoten)
  IF OLD.status IN ('declined', 'busy', 'missed', 'ended', 'failed') THEN
    NEW.status := OLD.status;
    NEW.started_at := OLD.started_at;
    NEW.ended_at := OLD.ended_at;
    NEW.duration_seconds := OLD.duration_seconds;
    NEW.updated_at := OLD.updated_at;
    RETURN NEW;
  END IF;

  IF v_is_privileged THEN
    RETURN NEW;
  END IF;

  -- 3. Matriks peran saat status berubah
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    IF v_uid = OLD.caller_id
       AND NEW.status IN ('answered', 'declined', 'busy', 'ringing') THEN
      RAISE EXCEPTION 'Pemanggil tidak diizinkan mengubah status panggilan ke %.',
        NEW.status
        USING ERRCODE = '42501';
    END IF;

    IF v_uid = OLD.receiver_id AND NEW.status = 'calling' THEN
      RAISE EXCEPTION 'Penerima tidak diizinkan mengembalikan status panggilan ke calling.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  -- 4. Transisi monoton
  IF OLD.status = 'ringing' AND NEW.status = 'calling' THEN
    NEW.status := OLD.status;
    NEW.started_at := OLD.started_at;
    NEW.ended_at := OLD.ended_at;
    NEW.duration_seconds := OLD.duration_seconds;
    NEW.updated_at := OLD.updated_at;
    RETURN NEW;
  END IF;

  IF OLD.status = 'answered'
     AND NEW.status NOT IN ('answered', 'ended', 'failed') THEN
    NEW.status := OLD.status;
    NEW.started_at := OLD.started_at;
    NEW.ended_at := OLD.ended_at;
    NEW.duration_seconds := OLD.duration_seconds;
    NEW.updated_at := OLD.updated_at;
    RETURN NEW;
  END IF;

  -- 5. Paksa updated_at ke jam server (aman dari clock skew / timestamp klien)
  NEW.updated_at := v_now;

  IF NEW.status IN ('calling', 'ringing') THEN
    NEW.started_at := OLD.started_at;
    NEW.ended_at := NULL;
    NEW.duration_seconds := 0;
  ELSIF NEW.status = 'answered' THEN
    NEW.started_at := GREATEST(
      OLD.created_at,
      LEAST(COALESCE(OLD.started_at, NEW.started_at, v_now), v_max_clock)
    );
    NEW.ended_at := NULL;
    NEW.duration_seconds := 0;
  ELSIF NEW.status IN ('declined', 'busy', 'missed', 'ended', 'failed') THEN
    -- Jangan biarkan update terminal mengarang started_at bila panggilan belum dijawab
    NEW.started_at := OLD.started_at;
    NEW.ended_at := GREATEST(
      COALESCE(NEW.started_at, OLD.created_at),
      LEAST(COALESCE(NEW.ended_at, v_now), v_max_clock)
    );
    IF NEW.started_at IS NULL THEN
      NEW.duration_seconds := 0;
    ELSE
      v_max_dur := GREATEST(
        0,
        FLOOR(EXTRACT(EPOCH FROM (NEW.ended_at - NEW.started_at)))::INTEGER
      );
      NEW.duration_seconds := GREATEST(
        0,
        LEAST(COALESCE(NEW.duration_seconds, v_max_dur), v_max_dur)
      );
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_calls_monotonic_transition ON public.calls;
CREATE TRIGGER trg_guard_calls_monotonic_transition
  BEFORE UPDATE ON public.calls
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_calls_monotonic_transition();

CREATE OR REPLACE FUNCTION public.transition_call_status(
  p_call_id UUID,
  p_new_status TEXT,
  p_started_at TIMESTAMPTZ DEFAULT NULL,
  p_ended_at TIMESTAMPTZ DEFAULT NULL,
  p_duration_seconds INTEGER DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_role TEXT := COALESCE(auth.role(), '');
  v_is_privileged BOOLEAN := (v_role = 'service_role');
  v_call RECORD;
  v_allowed BOOLEAN := FALSE;
  v_now TIMESTAMPTZ := NOW();
  v_max_clock TIMESTAMPTZ := v_now + INTERVAL '5 seconds';
  v_eff_started TIMESTAMPTZ;
  v_eff_ended TIMESTAMPTZ;
  v_eff_duration INTEGER;
  v_max_dur INTEGER;
BEGIN
  IF p_call_id IS NULL OR p_new_status IS NULL THEN
    RETURN FALSE;
  END IF;

  IF p_new_status NOT IN ('calling', 'ringing', 'answered', 'declined', 'busy', 'missed', 'ended', 'failed') THEN
    RAISE EXCEPTION 'Status panggilan tidak sah: %', p_new_status
      USING ERRCODE = '22023';
  END IF;

  IF NOT v_is_privileged THEN
    IF v_uid IS NULL OR NOT public.is_user_active() THEN
      RAISE EXCEPTION 'Pengguna tidak aktif atau tidak terotentikasi.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  SELECT id, caller_id, receiver_id, status, created_at, started_at, ended_at, duration_seconds
  INTO v_call
  FROM public.calls
  WHERE id = p_call_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN FALSE;
  END IF;

  IF NOT v_is_privileged
     AND v_uid IS DISTINCT FROM v_call.caller_id
     AND v_uid IS DISTINCT FROM v_call.receiver_id THEN
    RAISE EXCEPTION 'Akses ditolak: Anda bukan peserta panggilan ini.'
      USING ERRCODE = '42501';
  END IF;

  -- Status terminal bersifat final dan idempoten tanpa error
  IF v_call.status IN ('ended', 'missed', 'failed', 'declined', 'busy') THEN
    RETURN FALSE;
  END IF;

  -- Matriks peran saat status berubah
  IF NOT v_is_privileged AND p_new_status IS DISTINCT FROM v_call.status THEN
    IF v_uid = v_call.caller_id
       AND p_new_status IN ('answered', 'declined', 'busy', 'ringing') THEN
      RAISE EXCEPTION 'Pemanggil tidak diizinkan mengubah status panggilan ke %.',
        p_new_status
        USING ERRCODE = '42501';
    END IF;
    IF v_uid = v_call.receiver_id AND p_new_status = 'calling' THEN
      RAISE EXCEPTION 'Penerima tidak diizinkan mengembalikan status panggilan ke calling.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  v_allowed := CASE v_call.status
    WHEN 'calling' THEN p_new_status IN ('calling', 'ringing', 'answered', 'ended', 'missed', 'failed', 'declined', 'busy')
    WHEN 'ringing' THEN p_new_status IN ('ringing', 'answered', 'ended', 'missed', 'failed', 'declined', 'busy')
    WHEN 'answered' THEN p_new_status IN ('answered', 'ended', 'failed')
    ELSE FALSE
  END;

  IF NOT v_allowed THEN
    RETURN FALSE;
  END IF;

  IF p_new_status IN ('calling', 'ringing') THEN
    v_eff_started := v_call.started_at;
    v_eff_ended := NULL;
    v_eff_duration := 0;
  ELSIF p_new_status = 'answered' THEN
    v_eff_started := GREATEST(
      v_call.created_at,
      LEAST(COALESCE(v_call.started_at, p_started_at, v_now), v_max_clock)
    );
    v_eff_ended := NULL;
    v_eff_duration := 0;
  ELSE
    v_eff_started := v_call.started_at;
    v_eff_ended := GREATEST(
      COALESCE(v_eff_started, v_call.created_at),
      LEAST(COALESCE(p_ended_at, v_now), v_max_clock)
    );
    IF v_eff_started IS NULL THEN
      v_eff_duration := 0;
    ELSE
      v_max_dur := GREATEST(
        0,
        FLOOR(EXTRACT(EPOCH FROM (v_eff_ended - v_eff_started)))::INTEGER
      );
      v_eff_duration := GREATEST(
        0,
        LEAST(COALESCE(p_duration_seconds, v_max_dur), v_max_dur)
      );
    END IF;
  END IF;

  UPDATE public.calls
  SET status = p_new_status,
      started_at = v_eff_started,
      ended_at = v_eff_ended,
      duration_seconds = v_eff_duration,
      updated_at = v_now
  WHERE id = p_call_id;

  RETURN TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION public.hide_all_room_calls(p_room_id UUID)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
BEGIN
  IF v_user_id IS NULL OR NOT public.is_user_active() THEN
    RAISE EXCEPTION 'Not authenticated or suspended' USING ERRCODE = '42501';
  END IF;

  -- Pastikan pemanggil masih menjadi peserta aktif ruangan (deleted_at IS NULL)
  IF NOT EXISTS (
    SELECT 1 FROM public.room_participants
    WHERE room_id = p_room_id
      AND profile_id = v_user_id
      AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Not an active participant of this room' USING ERRCODE = '42501';
  END IF;

  INSERT INTO public.hidden_calls (profile_id, call_id)
  SELECT v_user_id, id
  FROM public.calls
  WHERE room_id = p_room_id
  ON CONFLICT (profile_id, call_id) DO NOTHING;
END;
$$;

-- ── 2. Soft-revoke perangkat (keputusan 2A) ──────────────────────────────────
CREATE OR REPLACE FUNCTION public.revoke_device(p_device_id TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_active_device_id TEXT;
  v_profile_fcm TEXT;
  v_revoked_fcm TEXT;
  v_rows INT := 0;
BEGIN
  IF v_user_id IS NULL OR NOT public.is_user_active() THEN
    RAISE EXCEPTION 'Tidak terotentikasi atau akun tersuspensi.'
      USING ERRCODE = '42501';
  END IF;

  IF p_device_id IS NULL OR btrim(p_device_id) = '' THEN
    RAISE EXCEPTION 'device_id wajib diisi' USING ERRCODE = '22023';
  END IF;

  -- Kunci baris profil terlebih dahulu (urutan kunci konsisten anti-deadlock)
  SELECT active_device_id, fcm_token
  INTO v_active_device_id, v_profile_fcm
  FROM public.profiles
  WHERE id = v_user_id
  FOR UPDATE;

  SELECT fcm_token INTO v_revoked_fcm
  FROM public.user_devices
  WHERE profile_id = v_user_id
    AND device_id = p_device_id;

  -- Hapus seluruh OTK belum terpakai milik perangkat yang dicabut
  DELETE FROM public.v2_one_time_prekeys
  WHERE profile_id = v_user_id
    AND device_id = p_device_id
    AND consumed_at IS NULL;

  -- Soft-revoke (pertahankan baris audit & epoch)
  UPDATE public.user_devices
  SET is_active = FALSE,
      protocol_v2_active = FALSE,
      revoked_at = COALESCE(revoked_at, NOW()),
      fcm_token = NULL
  WHERE profile_id = v_user_id
    AND device_id = p_device_id;
  GET DIAGNOSTICS v_rows = ROW_COUNT;

  IF v_rows > 0 AND (v_active_device_id = p_device_id
     OR (v_profile_fcm IS NOT NULL AND v_revoked_fcm IS NOT NULL AND v_profile_fcm = v_revoked_fcm)) THEN
    UPDATE public.profiles
    SET active_device_id = CASE
          WHEN active_device_id = p_device_id THEN NULL
          ELSE active_device_id
        END,
        active_device_epoch = CASE
          WHEN active_device_id = p_device_id THEN COALESCE(active_device_epoch, 1) + 1
          ELSE active_device_epoch
        END,
        fcm_token = CASE
          WHEN active_device_id = p_device_id
               OR (fcm_token IS NOT NULL AND v_revoked_fcm IS NOT NULL AND fcm_token = v_revoked_fcm)
            THEN NULL
          ELSE fcm_token
        END
    WHERE id = v_user_id;
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.cleanup_my_duplicate_devices()
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_active_device_id TEXT;
  v_profile_fcm TEXT;
  v_revoked_count INTEGER := 0;
  v_revoked_ids TEXT[] := '{}';
  v_active_revoked BOOLEAN := FALSE;
  v_fcm_matched BOOLEAN := FALSE;
BEGIN
  IF v_user_id IS NULL OR NOT public.is_user_active() THEN
    RAISE EXCEPTION 'Tidak terotentikasi atau akun tersuspensi.'
      USING ERRCODE = '42501';
  END IF;

  SELECT active_device_id, fcm_token
  INTO v_active_device_id, v_profile_fcm
  FROM public.profiles
  WHERE id = v_user_id
  FOR UPDATE;

  WITH ranked_devices AS (
    SELECT
      id,
      device_id,
      fcm_token,
      ROW_NUMBER() OVER (
        PARTITION BY profile_id, device_label, platform
        ORDER BY (device_id = v_active_device_id) DESC, last_seen_at DESC, created_at DESC
      ) AS rank_num
    FROM public.user_devices
    WHERE profile_id = v_user_id
      AND is_active = TRUE
  ),
  to_revoke AS (
    SELECT id, device_id, fcm_token
    FROM ranked_devices
    WHERE rank_num > 1
  ),
  updated AS (
    UPDATE public.user_devices ud
    SET is_active = FALSE,
        protocol_v2_active = FALSE,
        revoked_at = COALESCE(ud.revoked_at, NOW()),
        fcm_token = NULL
    FROM to_revoke tr
    WHERE ud.id = tr.id
    RETURNING tr.device_id, tr.fcm_token
  )
  SELECT
    COUNT(*)::INT,
    COALESCE(array_agg(device_id), '{}'),
    COALESCE(bool_or(device_id = v_active_device_id), FALSE),
    COALESCE(bool_or(v_profile_fcm IS NOT NULL AND fcm_token = v_profile_fcm), FALSE)
  INTO v_revoked_count, v_revoked_ids, v_active_revoked, v_fcm_matched
  FROM updated;

  IF array_length(v_revoked_ids, 1) IS NOT NULL THEN
    DELETE FROM public.v2_one_time_prekeys
    WHERE profile_id = v_user_id
      AND device_id = ANY(v_revoked_ids)
      AND consumed_at IS NULL;
  END IF;

  IF v_active_revoked OR v_fcm_matched THEN
    UPDATE public.profiles
    SET active_device_id = CASE WHEN v_active_revoked THEN NULL ELSE active_device_id END,
        active_device_epoch = CASE WHEN v_active_revoked THEN COALESCE(active_device_epoch, 1) + 1 ELSE active_device_epoch END,
        fcm_token = NULL
    WHERE id = v_user_id;
  END IF;

  RETURN v_revoked_count;
END;
$$;

DROP FUNCTION IF EXISTS public.list_my_devices();
CREATE OR REPLACE FUNCTION public.list_my_devices()
RETURNS SETOF public.user_devices
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_user_active() THEN
    RAISE EXCEPTION 'Tidak terotentikasi atau akun tersuspensi.'
      USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  SELECT *
  FROM public.user_devices
  WHERE profile_id = auth.uid()
    AND is_active = TRUE
  ORDER BY last_seen_at DESC;
END;
$$;

-- ── 3. Hardening RPC Protokol v2 ─────────────────────────────────────────────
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
  v_is_suspended BOOLEAN;
BEGIN
  IF p_user_id IS NULL OR p_device_id IS NULL OR btrim(p_device_id) = '' THEN
    RAISE EXCEPTION 'Identitas perangkat v2 tidak valid.' USING ERRCODE = '42501';
  END IF;

  SELECT active_device_id, COALESCE(active_device_epoch, 1), COALESCE(is_suspended, FALSE)
  INTO v_active_device_id, v_active_epoch, v_is_suspended
  FROM public.profiles
  WHERE id = p_user_id;

  IF NOT FOUND OR v_is_suspended THEN
    RAISE EXCEPTION 'Akun tidak ditemukan atau tersuspensi.' USING ERRCODE = '42501';
  END IF;

  IF v_active_device_id IS NULL
     OR v_active_device_id IS DISTINCT FROM p_device_id
     OR p_device_epoch IS DISTINCT FROM v_active_epoch THEN
    RAISE EXCEPTION 'Perangkat tidak aktif atau device_epoch basi.'
      USING ERRCODE = '42501';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.user_devices ud
    WHERE ud.profile_id = p_user_id
      AND ud.device_id = p_device_id
      AND ud.is_active = TRUE
  ) THEN
    RAISE EXCEPTION 'Baris perangkat tidak aktif di user_devices.'
      USING ERRCODE = '42501';
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.assert_active_v2_device(UUID, TEXT, BIGINT) FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS public.v2_prekey_claim_target_rate_limits (
  target_id UUID PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  window_started_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  claim_count INTEGER NOT NULL DEFAULT 1
);

ALTER TABLE public.v2_prekey_claim_target_rate_limits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.v2_prekey_claim_target_rate_limits FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.v2_prekey_claim_target_rate_limits TO service_role;

CREATE TABLE IF NOT EXISTS public.v2_prekey_claim_caller_rate_limits (
  caller_id UUID PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  window_started_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  claim_count INTEGER NOT NULL DEFAULT 1
);

ALTER TABLE public.v2_prekey_claim_caller_rate_limits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.v2_prekey_claim_caller_rate_limits FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.v2_prekey_claim_caller_rate_limits TO service_role;

-- Bersihkan baris OTK lama yang sempat menyimpan retensi consumed_by
DELETE FROM public.v2_one_time_prekeys
WHERE consumed_at IS NOT NULL OR consumed_by IS NOT NULL;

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
SET search_path = public, pg_temp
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
  v_item_key_id TEXT;
  v_item_pub TEXT;
  v_item_sig TEXT;
BEGIN
  IF v_user_id IS NULL OR NOT public.is_user_active() THEN
    RAISE EXCEPTION 'Tidak terotentikasi atau akun tersuspensi.' USING ERRCODE = '42501';
  END IF;

  IF p_device_id IS NULL OR btrim(p_device_id) = '' OR octet_length(p_device_id) > 128 THEN
    RAISE EXCEPTION 'device_id tidak valid' USING ERRCODE = '22023';
  END IF;

  IF COALESCE(p_device_epoch, 0) < 1 THEN
    RAISE EXCEPTION 'device_epoch tidak valid' USING ERRCODE = '22023';
  END IF;

  IF COALESCE(p_bundle_serial, 0) < 1 THEN
    RAISE EXCEPTION 'bundle_serial minimal 1' USING ERRCODE = '22023';
  END IF;

  -- Batas ukuran octet_length seluruh field sebelum loop/query berat
  IF COALESCE(btrim(p_identity_x25519), '') = '' OR octet_length(p_identity_x25519) > 128
     OR COALESCE(btrim(p_identity_ed25519), '') = '' OR octet_length(p_identity_ed25519) > 128
     OR COALESCE(btrim(p_pq_pk), '') = '' OR octet_length(p_pq_pk) > 4096
     OR COALESCE(btrim(p_bundle_signature), '') = '' OR octet_length(p_bundle_signature) > 256 THEN
    RAISE EXCEPTION 'Field kunci identitas, pq_pk, atau signature kosong/terlalu besar'
      USING ERRCODE = '22023';
  END IF;

  -- Validasi panjang array SEBELUM loop
  IF p_olm_otks IS NOT NULL THEN
    IF jsonb_typeof(p_olm_otks) <> 'array' THEN
      RAISE EXCEPTION 'p_olm_otks harus berupa JSON array' USING ERRCODE = '22023';
    END IF;
    IF jsonb_array_length(p_olm_otks) > 100 THEN
      RAISE EXCEPTION 'Batch p_olm_otks melebihi batas 100' USING ERRCODE = '22023';
    END IF;
  END IF;

  IF p_pq_opks IS NOT NULL THEN
    IF jsonb_typeof(p_pq_opks) <> 'array' THEN
      RAISE EXCEPTION 'p_pq_opks harus berupa JSON array' USING ERRCODE = '22023';
    END IF;
    IF jsonb_array_length(p_pq_opks) > 100 THEN
      RAISE EXCEPTION 'Batch p_pq_opks melebihi batas 100' USING ERRCODE = '22023';
    END IF;
  END IF;

  -- Tutup TOCTOU: kunci baris profiles FOR SHARE sebelum assert_active_v2_device
  PERFORM 1
  FROM public.profiles
  WHERE id = v_user_id
  FOR SHARE;

  PERFORM public.assert_active_v2_device(v_user_id, p_device_id, p_device_epoch);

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

  DELETE FROM public.v2_one_time_prekeys
  WHERE profile_id = v_user_id
    AND device_id <> p_device_id
    AND consumed_at IS NULL;

  IF p_olm_fallback IS NOT NULL AND jsonb_typeof(p_olm_fallback) = 'object' THEN
    v_fb_key_id := btrim(COALESCE(p_olm_fallback->>'key_id', ''));
    v_fb_pub := btrim(COALESCE(p_olm_fallback->>'public_key', ''));
    v_fb_sig := btrim(COALESCE(p_olm_fallback->>'signature', ''));
    IF v_fb_key_id <> '' OR v_fb_pub <> '' OR v_fb_sig <> '' THEN
      IF v_fb_key_id = '' OR octet_length(v_fb_key_id) > 128
         OR v_fb_pub = '' OR octet_length(v_fb_pub) > 256
         OR v_fb_sig = '' OR octet_length(v_fb_sig) > 256 THEN
        RAISE EXCEPTION 'Field olm_fallback tidak valid atau terlalu besar'
          USING ERRCODE = '22023';
      END IF;
    END IF;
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

  IF p_olm_otks IS NOT NULL THEN
    FOR v_item IN SELECT * FROM jsonb_array_elements(p_olm_otks) LOOP
      v_item_key_id := btrim(COALESCE(v_item->>'key_id', ''));
      v_item_pub := btrim(COALESCE(v_item->>'public_key', ''));
      v_item_sig := btrim(COALESCE(v_item->>'signature', ''));
      IF v_item_key_id = '' OR octet_length(v_item_key_id) > 128
         OR v_item_pub = '' OR octet_length(v_item_pub) > 256
         OR v_item_sig = '' OR octet_length(v_item_sig) > 256 THEN
        RAISE EXCEPTION 'Item olm_otks tidak valid atau terlalu besar'
          USING ERRCODE = '22023';
      END IF;
      INSERT INTO public.v2_one_time_prekeys (
        profile_id, device_id, key_kind, key_id, public_key, signature
      )
      VALUES (
        v_user_id, p_device_id, 'olm_otk',
        v_item_key_id, v_item_pub, v_item_sig
      )
      ON CONFLICT (profile_id, device_id, key_kind, key_id) DO NOTHING;
    END LOOP;
  END IF;

  IF p_pq_opks IS NOT NULL THEN
    FOR v_item IN SELECT * FROM jsonb_array_elements(p_pq_opks) LOOP
      v_item_key_id := btrim(COALESCE(v_item->>'key_id', ''));
      v_item_pub := btrim(COALESCE(v_item->>'public_key', ''));
      v_item_sig := btrim(COALESCE(v_item->>'signature', ''));
      -- Wajib signature non-kosong pada pq_opks
      IF v_item_key_id = '' OR octet_length(v_item_key_id) > 128
         OR v_item_pub = '' OR octet_length(v_item_pub) > 4096
         OR v_item_sig = '' OR octet_length(v_item_sig) > 256 THEN
        RAISE EXCEPTION 'Item pq_opks wajib memiliki key_id, public_key, dan signature non-kosong dengan ukuran valid'
          USING ERRCODE = '22023';
      END IF;
      INSERT INTO public.v2_one_time_prekeys (
        profile_id, device_id, key_kind, key_id, public_key, signature
      )
      VALUES (
        v_user_id, p_device_id, 'pq_opk',
        v_item_key_id, v_item_pub, v_item_sig
      )
      ON CONFLICT (profile_id, device_id, key_kind, key_id) DO NOTHING;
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

CREATE OR REPLACE FUNCTION public.claim_v2_prekey_bundle(p_target_profile_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
  v_now TIMESTAMPTZ := NOW();
  v_rl public.v2_prekey_claim_rate_limits%ROWTYPE;
  v_trl public.v2_prekey_claim_target_rate_limits%ROWTYPE;
  v_crl public.v2_prekey_claim_caller_rate_limits%ROWTYPE;
  v_target_exists BOOLEAN := FALSE;
  v_target_active_device TEXT;
  v_target_active_epoch BIGINT;
  v_target_suspended BOOLEAN;
  v_bundle public.v2_identity_bundles%ROWTYPE;
  v_olm_key_id TEXT;
  v_olm_pub TEXT;
  v_olm_sig TEXT;
  v_pq_key_id TEXT;
  v_pq_pub TEXT;
  v_pq_sig TEXT;
  v_rem_olm INT;
  v_rem_pq INT;
BEGIN
  IF v_caller_id IS NULL OR NOT public.is_user_active() THEN
    RAISE EXCEPTION 'Tidak terotentikasi atau akun tersuspensi.' USING ERRCODE = '42501';
  END IF;

  IF p_target_profile_id IS NULL THEN
    RAISE EXCEPTION 'target_profile_id wajib diisi' USING ERRCODE = '22023';
  END IF;

  IF p_target_profile_id = v_caller_id THEN
    RAISE EXCEPTION 'Self-claim bundle v2 ditolak.' USING ERRCODE = '42501';
  END IF;

  -- Kunci profil target FOR SHARE (atau catat ketidakadaan untuk RL caller)
  SELECT active_device_id, COALESCE(active_device_epoch, 1), COALESCE(is_suspended, FALSE)
  INTO v_target_active_device, v_target_active_epoch, v_target_suspended
  FROM public.profiles
  WHERE id = p_target_profile_id
  FOR SHARE;
  v_target_exists := FOUND;

  -- 0. Target UUID tidak ada: hitung pada caller RL dan RETURN tanpa rollback
  IF NOT v_target_exists THEN
    INSERT INTO public.v2_prekey_claim_caller_rate_limits (
      caller_id, window_started_at, claim_count
    )
    VALUES (v_caller_id, v_now, 0)
    ON CONFLICT (caller_id) DO NOTHING;

    SELECT * INTO v_crl
    FROM public.v2_prekey_claim_caller_rate_limits
    WHERE caller_id = v_caller_id
    FOR UPDATE;

    IF v_crl.window_started_at + INTERVAL '10 minutes' <= v_now THEN
      UPDATE public.v2_prekey_claim_caller_rate_limits
      SET window_started_at = v_now, claim_count = 1
      WHERE caller_id = v_caller_id;
    ELSE
      IF v_crl.claim_count >= 30 THEN
        RAISE EXCEPTION 'Rate limit klaim prekey terlampaui (maks 30 per 10 menit)'
          USING ERRCODE = '42501';
      END IF;
      UPDATE public.v2_prekey_claim_caller_rate_limits
      SET claim_count = v_crl.claim_count + 1
      WHERE caller_id = v_caller_id;
    END IF;

    RETURN jsonb_build_object(
      'ok', false,
      'error_code', '42501',
      'error', 'Tidak diizinkan mengklaim bundle v2 target tanpa relasi aktif'
    );
  END IF;

  -- 1. Rate limit per pasangan (caller_id, target_id): maks 10 klaim / 10 menit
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

  -- 2. Relasi akses gagal: RETURN terstruktur agar counter pasangan tidak di-rollback
  --    dan orang asing tidak mencemari rate limit global target.
  IF NOT public.can_access_v2_peer_bundle(v_caller_id, p_target_profile_id) THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error_code', '42501',
      'error', 'Tidak diizinkan mengklaim bundle v2 target tanpa relasi aktif'
    );
  END IF;

  -- 3. Rate limit global per target: maks 30 klaim / 10 menit (dihitung sebelum cek bundle)
  INSERT INTO public.v2_prekey_claim_target_rate_limits (
    target_id, window_started_at, claim_count
  )
  VALUES (p_target_profile_id, v_now, 0)
  ON CONFLICT (target_id) DO NOTHING;

  SELECT * INTO v_trl
  FROM public.v2_prekey_claim_target_rate_limits
  WHERE target_id = p_target_profile_id
  FOR UPDATE;

  IF v_trl.window_started_at + INTERVAL '10 minutes' <= v_now THEN
    UPDATE public.v2_prekey_claim_target_rate_limits
    SET window_started_at = v_now, claim_count = 1
    WHERE target_id = p_target_profile_id;
  ELSE
    IF v_trl.claim_count >= 30 THEN
      RAISE EXCEPTION 'Rate limit global klaim prekey target terlampaui (maks 30 per 10 menit)'
        USING ERRCODE = '42501';
    END IF;
    UPDATE public.v2_prekey_claim_target_rate_limits
    SET claim_count = v_trl.claim_count + 1
    WHERE target_id = p_target_profile_id;
  END IF;

  -- 4. Target tersuspensi / perangkat nonaktif: RETURN tanpa rollback counter
  IF v_target_suspended OR v_target_active_device IS NULL THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error_code', 'P0002',
      'error', 'Bundle v2 target tidak tersedia atau perangkat nonaktif'
    );
  END IF;

  SELECT b.* INTO v_bundle
  FROM public.v2_identity_bundles b
  JOIN public.user_devices ud
    ON ud.profile_id = b.profile_id
   AND ud.device_id = b.device_id
  WHERE b.profile_id = p_target_profile_id
    AND b.device_id = v_target_active_device
    AND b.device_epoch = v_target_active_epoch
    AND ud.is_active = TRUE
    AND ud.protocol_v2_active = TRUE;

  -- 5. Bundle tidak ditemukan / perangkat dicabut: RETURN tanpa rollback counter
  IF v_bundle.profile_id IS NULL THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error_code', 'P0002',
      'error', 'Bundle v2 target tidak ditemukan atau perangkat sudah dicabut'
    );
  END IF;

  -- 6. Konsumsi atomik DELETE ... RETURNING (tanpa retensi metadata consumed_by)
  WITH picked AS (
    SELECT id
    FROM public.v2_one_time_prekeys
    WHERE profile_id = p_target_profile_id
      AND device_id = v_bundle.device_id
      AND key_kind = 'olm_otk'
      AND consumed_at IS NULL
    ORDER BY created_at ASC, id ASC
    FOR UPDATE SKIP LOCKED
    LIMIT 1
  )
  DELETE FROM public.v2_one_time_prekeys t
  USING picked
  WHERE t.id = picked.id
  RETURNING t.key_id, t.public_key, t.signature
  INTO v_olm_key_id, v_olm_pub, v_olm_sig;

  WITH picked_pq AS (
    SELECT id
    FROM public.v2_one_time_prekeys
    WHERE profile_id = p_target_profile_id
      AND device_id = v_bundle.device_id
      AND key_kind = 'pq_opk'
      AND consumed_at IS NULL
    ORDER BY created_at ASC, id ASC
    FOR UPDATE SKIP LOCKED
    LIMIT 1
  )
  DELETE FROM public.v2_one_time_prekeys t
  USING picked_pq
  WHERE t.id = picked_pq.id
  RETURNING t.key_id, t.public_key, t.signature
  INTO v_pq_key_id, v_pq_pub, v_pq_sig;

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
    'ok', true,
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
      WHEN v_olm_key_id IS NOT NULL THEN jsonb_build_object(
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
      v_olm_key_id IS NULL
      AND COALESCE(v_bundle.olm_fallback_key_id, '') <> ''
      AND COALESCE(v_bundle.olm_fallback_public_key, '') <> ''
      AND COALESCE(v_bundle.olm_fallback_signature, '') <> ''
    ),
    'pq_opk', CASE
      WHEN v_pq_key_id IS NOT NULL THEN jsonb_build_object(
        'key_id', v_pq_key_id,
        'public_key', v_pq_pub,
        'signature', v_pq_sig
      )
      ELSE NULL
    END,
    'remaining_olm_otk_count', v_rem_olm,
    'remaining_pq_opk_count', v_rem_pq
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.bump_group_epoch(p_room_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_room_type TEXT;
  v_enc_ver INT;
  v_role TEXT;
  v_new_epoch BIGINT;
BEGIN
  IF v_user_id IS NULL OR NOT public.is_user_active() THEN
    RAISE EXCEPTION 'Tidak terotentikasi atau akun tersuspensi.' USING ERRCODE = '42501';
  END IF;

  SELECT room_type, COALESCE(encryption_version, 0)
  INTO v_room_type, v_enc_ver
  FROM public.chat_rooms
  WHERE id = p_room_id
  FOR UPDATE;

  IF v_room_type IS NULL THEN
    RAISE EXCEPTION 'Ruang obrolan tidak ditemukan' USING ERRCODE = 'P0002';
  END IF;

  IF v_room_type <> 'group' THEN
    RAISE EXCEPTION 'bump_group_epoch hanya berlaku untuk ruang grup' USING ERRCODE = '22023';
  END IF;

  IF v_enc_ver < 2 THEN
    RAISE EXCEPTION 'bump_group_epoch hanya berlaku untuk grup Protokol v2' USING ERRCODE = '42501';
  END IF;

  SELECT role INTO v_role
  FROM public.room_participants
  WHERE room_id = p_room_id
    AND profile_id = v_user_id
    AND deleted_at IS NULL;

  IF v_role IS NULL OR v_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Hanya pemilik atau admin grup yang dapat menaikkan group_epoch'
      USING ERRCODE = '42501';
  END IF;

  UPDATE public.chat_rooms
  SET group_epoch = COALESCE(group_epoch, 1) + 1
  WHERE id = p_room_id
  RETURNING group_epoch INTO v_new_epoch;

  RETURN jsonb_build_object(
    'success', true,
    'group_epoch', v_new_epoch
  );
END;
$$;

-- ── 4. Perbaikan 119/196: upgrade_group_encryption_version, anti-resurrection, CHECK 0..2 ─
CREATE OR REPLACE FUNCTION public.upgrade_group_encryption_version(p_room_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_role TEXT;
  v_room_type TEXT;
  v_current_version INT;
BEGIN
  IF v_user_id IS NULL OR NOT public.is_user_active() THEN
    RAISE EXCEPTION 'Tidak terotentikasi atau akun tersuspensi.' USING ERRCODE = '42501';
  END IF;

  SELECT room_type, encryption_version
  INTO v_room_type, v_current_version
  FROM public.chat_rooms
  WHERE id = p_room_id
  FOR UPDATE;

  IF v_room_type IS NULL THEN
    RAISE EXCEPTION 'Ruang obrolan tidak ditemukan' USING ERRCODE = 'P0002';
  END IF;

  IF v_room_type <> 'group' THEN
    RAISE EXCEPTION 'Hanya ruang obrolan grup yang dapat ditingkatkan ke E2EE Sender Keys'
      USING ERRCODE = '22023';
  END IF;

  SELECT role INTO v_role
  FROM public.room_participants
  WHERE room_id = p_room_id
    AND profile_id = v_user_id
    AND deleted_at IS NULL;

  IF v_role IS NULL OR v_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Hanya Admin atau Pemilik grup yang dapat meningkatkan enkripsi grup'
      USING ERRCODE = '42501';
  END IF;

  IF COALESCE(v_current_version, 0) >= 1 THEN
    RETURN jsonb_build_object(
      'success', true,
      'encryption_version', v_current_version,
      'message', 'Grup sudah berada pada versi E2EE'
    );
  END IF;

  -- Tanpa updated_at = NOW() (kolom chat_rooms.updated_at tidak ada)
  UPDATE public.chat_rooms
  SET encryption_version = 1
  WHERE id = p_room_id
    AND room_type = 'group';

  RETURN jsonb_build_object(
    'success', true,
    'encryption_version', 1,
    'message', 'Grup berhasil ditingkatkan ke E2EE Signal Sender Keys'
  );
END;
$$;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_messages_encryption_version_range'
      AND conrelid = 'public.messages'::regclass
  ) THEN
    ALTER TABLE public.messages
      ADD CONSTRAINT chk_messages_encryption_version_range
      CHECK (encryption_version BETWEEN 0 AND 2);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_chat_rooms_encryption_version_range'
      AND conrelid = 'public.chat_rooms'::regclass
  ) THEN
    ALTER TABLE public.chat_rooms
      ADD CONSTRAINT chk_chat_rooms_encryption_version_range
      CHECK (encryption_version BETWEEN 0 AND 2);
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.enforce_room_encryption_v2()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_room_type TEXT;
  v_room_enc_ver INT;
  v_msg_type TEXT;
  v_is_encrypted BOOLEAN;
  v_msg_enc_ver INT;
  v_is_control BOOLEAN;
  v_is_tombstone BOOLEAN;
BEGIN
  IF COALESCE(auth.role(), '') = 'service_role'
     OR (auth.uid() IS NULL AND session_user IN ('postgres', 'supabase_admin')) THEN
    RETURN NEW;
  END IF;

  -- Anti-resurrection tombstone (TRUE -> FALSE ditolak)
  IF TG_OP = 'UPDATE' THEN
    IF (COALESCE(OLD.is_deleted, FALSE) = TRUE AND COALESCE(NEW.is_deleted, FALSE) = FALSE)
       OR (COALESCE(OLD.is_silent_deleted, FALSE) = TRUE AND COALESCE(NEW.is_silent_deleted, FALSE) = FALSE) THEN
      RAISE EXCEPTION 'Kebangkitan tombstone pesan ditolak.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  SELECT cr.room_type, COALESCE(cr.encryption_version, 0)
  INTO v_room_type, v_room_enc_ver
  FROM public.chat_rooms AS cr
  WHERE cr.id = NEW.room_id;

  IF v_room_type IS NULL THEN
    RAISE EXCEPTION 'Ruang obrolan tidak ditemukan.'
      USING ERRCODE = '42501';
  END IF;

  v_msg_type := COALESCE(NEW.msg_type, 'text');
  v_is_encrypted := COALESCE(NEW.is_encrypted, FALSE);
  v_msg_enc_ver := COALESCE(NEW.encryption_version, 0);
  v_is_control := COALESCE(NEW.is_control_event, FALSE);
  v_is_tombstone := COALESCE(NEW.is_deleted, FALSE)
                    OR COALESCE(NEW.is_silent_deleted, FALSE);

  -- Batas rentang encryption_version 0..2
  IF v_msg_enc_ver < 0 OR v_msg_enc_ver > 2 THEN
    RAISE EXCEPTION 'encryption_version % di luar rentang yang diizinkan (0..2).',
      v_msg_enc_ver
      USING ERRCODE = '42501';
  END IF;

  IF v_is_control AND (v_msg_type <> 'system' OR NOT v_is_encrypted) THEN
    RAISE EXCEPTION 'is_control_event hanya sah untuk msg_type=system dengan is_encrypted=true.'
      USING ERRCODE = '42501';
  END IF;

  IF v_msg_type = 'system' AND NOT v_is_encrypted THEN
    RAISE EXCEPTION 'Pesan msg_type=system plaintext ditolak.'
      USING ERRCODE = '42501';
  END IF;

  IF v_room_enc_ver < 2 AND v_msg_enc_ver >= 2 THEN
    RAISE EXCEPTION 'encryption_version % tidak sah untuk room versi %.',
      v_msg_enc_ver, v_room_enc_ver
      USING ERRCODE = '42501';
  END IF;

  IF v_is_tombstone THEN
    IF TG_OP = 'INSERT' THEN
      IF COALESCE(NEW.content, '') <> '' OR NEW.media_url IS NOT NULL THEN
        RAISE EXCEPTION 'Insert tombstone wajib memiliki content kosong dan media_url NULL.'
          USING ERRCODE = '42501';
      END IF;
      RETURN NEW;
    ELSE
      IF (COALESCE(NEW.content, '') = '' AND NEW.media_url IS NULL)
         OR (NEW.content IS NOT DISTINCT FROM OLD.content
             AND NEW.media_url IS NOT DISTINCT FROM OLD.media_url) THEN
        RETURN NEW;
      END IF;
      RAISE EXCEPTION 'Update tombstone tidak boleh menulis content atau media_url baru.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  IF v_room_type = 'group' AND v_room_enc_ver >= 1 THEN
    IF NOT v_is_encrypted THEN
      RAISE EXCEPTION 'Pesan tidak terenkripsi ditolak pada grup E2EE (v1+).'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  IF v_room_enc_ver >= 2 THEN
    IF NOT v_is_encrypted THEN
      RAISE EXCEPTION 'Pesan tidak terenkripsi ditolak pada room Protokol v2.'
        USING ERRCODE = '42501';
    END IF;

    IF v_msg_enc_ver < v_room_enc_ver THEN
      RAISE EXCEPTION 'Downgrade encryption_version ditolak (% < %).',
        v_msg_enc_ver, v_room_enc_ver
        USING ERRCODE = '42501';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.guard_messages_classification_immutable()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF current_user IN ('authenticated', 'anon') THEN
    IF (COALESCE(OLD.is_deleted, FALSE) = TRUE AND COALESCE(NEW.is_deleted, FALSE) = FALSE)
       OR (COALESCE(OLD.is_silent_deleted, FALSE) = TRUE AND COALESCE(NEW.is_silent_deleted, FALSE) = FALSE) THEN
      RAISE EXCEPTION 'Kebangkitan tombstone pesan tidak diizinkan.'
        USING ERRCODE = '42501';
    END IF;

    IF NEW.room_id IS DISTINCT FROM OLD.room_id
       OR NEW.sender_id IS DISTINCT FROM OLD.sender_id
       OR NEW.msg_type IS DISTINCT FROM OLD.msg_type
       OR NEW.is_encrypted IS DISTINCT FROM OLD.is_encrypted
       OR NEW.encryption_version IS DISTINCT FROM OLD.encryption_version
       OR NEW.is_control_event IS DISTINCT FROM OLD.is_control_event
       OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
      RAISE EXCEPTION 'Kolom klasifikasi pesan tidak dapat diubah secara langsung.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

-- ── 5. Rate limit Edge berbasis DB (tanpa fallback in-memory) ────────────────
CREATE TABLE IF NOT EXISTS public.edge_rate_limits (
  bucket_key TEXT PRIMARY KEY,
  window_started_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  request_count INTEGER NOT NULL DEFAULT 1,
  expires_at TIMESTAMPTZ NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_edge_rate_limits_expires_at
  ON public.edge_rate_limits (expires_at);

ALTER TABLE public.edge_rate_limits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.edge_rate_limits FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.edge_rate_limits TO service_role;

CREATE OR REPLACE FUNCTION public.consume_edge_rate_limit(
  p_bucket_key TEXT,
  p_max_requests INTEGER,
  p_window_seconds INTEGER
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role TEXT := COALESCE(auth.role(), '');
  v_now TIMESTAMPTZ := NOW();
  v_window INTERVAL;
  v_count INTEGER;
BEGIN
  IF v_role <> 'service_role'
     AND NOT (auth.uid() IS NULL AND session_user IN ('postgres', 'supabase_admin')) THEN
    RAISE EXCEPTION 'Akses ditolak: khusus service_role.' USING ERRCODE = '42501';
  END IF;

  IF p_bucket_key IS NULL OR btrim(p_bucket_key) = '' OR octet_length(p_bucket_key) > 256
     OR p_max_requests IS NULL OR p_max_requests < 1
     OR p_window_seconds IS NULL OR p_window_seconds < 1 THEN
    RETURN FALSE;
  END IF;

  v_window := make_interval(secs => p_window_seconds);

  INSERT INTO public.edge_rate_limits (
    bucket_key, window_started_at, request_count, expires_at
  )
  VALUES (
    p_bucket_key, v_now, 1, v_now + v_window
  )
  ON CONFLICT (bucket_key) DO UPDATE SET
    window_started_at = CASE
      WHEN public.edge_rate_limits.expires_at <= v_now THEN v_now
      ELSE public.edge_rate_limits.window_started_at
    END,
    request_count = CASE
      WHEN public.edge_rate_limits.expires_at <= v_now THEN 1
      ELSE public.edge_rate_limits.request_count + 1
    END,
    expires_at = CASE
      WHEN public.edge_rate_limits.expires_at <= v_now THEN v_now + v_window
      ELSE public.edge_rate_limits.expires_at
    END
  RETURNING request_count INTO v_count;

  RETURN v_count <= p_max_requests;
END;
$$;

REVOKE ALL ON FUNCTION public.consume_edge_rate_limit(TEXT, INTEGER, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.consume_edge_rate_limit(TEXT, INTEGER, INTEGER) TO service_role;

CREATE OR REPLACE FUNCTION public.purge_expired_edge_rate_limits()
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_deleted INTEGER := 0;
BEGIN
  IF COALESCE(auth.role(), '') <> 'service_role'
     AND NOT (auth.uid() IS NULL AND session_user IN ('postgres', 'supabase_admin')) THEN
    RAISE EXCEPTION 'Akses ditolak: khusus service_role.' USING ERRCODE = '42501';
  END IF;

  DELETE FROM public.edge_rate_limits
  WHERE expires_at <= NOW();
  GET DIAGNOSTICS v_deleted = ROW_COUNT;
  RETURN v_deleted;
END;
$$;

REVOKE ALL ON FUNCTION public.purge_expired_edge_rate_limits() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.purge_expired_edge_rate_limits() TO service_role;

DO $$
BEGIN
  IF to_regclass('cron.job') IS NULL THEN
    RAISE NOTICE 'pg_cron tidak tersedia; lewati jadwal purge_expired_edge_rate_limits_job.';
    RETURN;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM cron.job WHERE jobname = 'purge_expired_edge_rate_limits_job'
  ) THEN
    PERFORM cron.schedule(
      'purge_expired_edge_rate_limits_job',
      '*/15 * * * *',
      'SELECT public.purge_expired_edge_rate_limits();'
    );
  END IF;
END $$;

-- ── 6. Indeks performa & get_user_inbox LATERAL ──────────────────────────────
CREATE INDEX IF NOT EXISTS idx_calls_room_created_at
  ON public.calls (room_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_calls_receiver_status_created_at
  ON public.calls (receiver_id, status, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_calls_caller_created_at
  ON public.calls (caller_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_messages_auto_delete_at_partial
  ON public.messages (auto_delete_at)
  WHERE auto_delete_at IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_messages_silent_deleted_at_partial
  ON public.messages (deleted_at)
  WHERE is_silent_deleted = TRUE AND deleted_at IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_chat_rooms_scheduled_wipe_partial
  ON public.chat_rooms (scheduled_wipe_target_at)
  WHERE scheduled_wipe_target_at IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_chat_rooms_pinned_message_partial
  ON public.chat_rooms (pinned_message_id)
  WHERE pinned_message_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public.get_user_inbox()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_user_id UUID := auth.uid();
    v_result JSONB;
BEGIN
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Tidak terotentikasi' USING ERRCODE = '42501';
    END IF;

    WITH my_rooms AS (
        SELECT
            rp.room_id,
            rp.is_muted,
            rp.is_archived,
            rp.last_read_at,
            rp.history_cleared_at,
            cr.room_type,
            cr.name AS group_name,
            cr.avatar_url AS group_avatar_url,
            COALESCE(cr.encryption_version, 0) AS encryption_version,
            COALESCE(cr.group_epoch, 1) AS group_epoch
        FROM public.room_participants rp
        JOIN public.chat_rooms cr ON cr.id = rp.room_id
        WHERE rp.profile_id = v_user_id
          AND rp.deleted_at IS NULL
    ),
    me AS (
        SELECT display_name, full_name, username, avatar_url
        FROM public.public_profiles
        WHERE id = v_user_id
    ),
    direct_counterparts AS (
        SELECT DISTINCT ON (mr.room_id)
            mr.room_id,
            p.id AS other_user_id,
            p.username,
            p.full_name,
            p.display_name,
            p.avatar_url,
            other_rp.last_read_at AS other_last_read_at
        FROM my_rooms mr
        JOIN public.room_participants other_rp
            ON other_rp.room_id = mr.room_id
           AND other_rp.profile_id != v_user_id
        JOIN public.public_profiles p
            ON p.id = other_rp.profile_id
        WHERE mr.room_type != 'group'
        ORDER BY mr.room_id, other_rp.deleted_at NULLS FIRST
    ),
    group_member_counts AS (
        SELECT
            mr.room_id,
            COUNT(DISTINCT grp.profile_id)::INT AS member_count
        FROM my_rooms mr
        JOIN public.room_participants grp
            ON grp.room_id = mr.room_id
           AND grp.deleted_at IS NULL
        WHERE mr.room_type = 'group'
        GROUP BY mr.room_id
    ),
    unread_counts AS (
        SELECT
            mr.room_id,
            COUNT(m.id)::INT AS unread_count
        FROM my_rooms mr
        JOIN public.messages m
            ON m.room_id = mr.room_id
           AND m.sender_id != v_user_id
           AND m.is_deleted = FALSE
           AND m.is_silent_deleted = FALSE
           AND m.is_control_event = FALSE
           AND NOT (m.msg_type = 'system' AND m.is_encrypted = TRUE)
           AND NOT EXISTS (
               SELECT 1 FROM public.hidden_messages hm
               WHERE hm.message_id = m.id
                 AND hm.profile_id = v_user_id
           )
           AND (mr.last_read_at IS NULL OR m.created_at > mr.last_read_at)
           AND (mr.history_cleared_at IS NULL OR m.created_at > mr.history_cleared_at)
        GROUP BY mr.room_id
    )
    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'id', mr.room_id,
                'roomType', mr.room_type,
                'isGroup', (mr.room_type = 'group'),
                'isGuardian', (mr.room_type = 'guardian'),
                'isMuted', COALESCE(mr.is_muted, FALSE),
                'isArchived', COALESCE(mr.is_archived, FALSE),
                'encryptionVersion', mr.encryption_version,
                'groupEpoch', mr.group_epoch,
                'otherUserId', CASE
                    WHEN mr.room_type = 'group' THEN v_user_id::TEXT
                    ELSE COALESCE(dc.other_user_id::TEXT, v_user_id::TEXT)
                END,
                'otherLastReadAt', CASE
                    WHEN mr.room_type = 'group' THEN NULL
                    ELSE dc.other_last_read_at
                END,
                'name', CASE
                    WHEN mr.room_type = 'group' THEN
                        COALESCE(NULLIF(mr.group_name, ''), 'Grup Mekaar')
                    ELSE
                        COALESCE(NULLIF(dc.display_name, ''), NULLIF(dc.full_name, ''), NULLIF(dc.username, ''), NULLIF(me.display_name, ''), NULLIF(me.full_name, ''), NULLIF(me.username, ''), 'User')
                END,
                'avatar', CASE
                    WHEN mr.room_type = 'group' THEN
                        UPPER(SUBSTRING(COALESCE(NULLIF(mr.group_name, ''), 'G'), 1, 1))
                    ELSE
                        UPPER(SUBSTRING(COALESCE(NULLIF(dc.display_name, ''), NULLIF(dc.full_name, ''), NULLIF(dc.username, ''), NULLIF(me.display_name, ''), NULLIF(me.full_name, ''), NULLIF(me.username, ''), 'U'), 1, 1))
                END,
                'avatarUrl', CASE
                    WHEN mr.room_type = 'group' THEN mr.group_avatar_url
                    ELSE COALESCE(dc.avatar_url, me.avatar_url)
                END,
                'memberCount', COALESCE(gmc.member_count, 0),
                'unreadCount', COALESCE(uc.unread_count, 0),
                'timestamp', lm.created_at,
                'lastMessage', CASE
                    WHEN lm.message_id IS NOT NULL THEN jsonb_build_object(
                        'id', lm.message_id,
                        'roomId', lm.room_id,
                        'senderId', lm.sender_id,
                        'content', lm.content,
                        'mediaUrl', lm.media_url,
                        'msgType', lm.msg_type,
                        'type', lm.msg_type,
                        'isViewOnce', lm.is_view_once,
                        'isOpened', lm.is_opened,
                        'openedAt', lm.opened_at,
                        'replyToId', lm.reply_to_id,
                        'isEncrypted', lm.is_encrypted,
                        'encryptionVersion', lm.encryption_version,
                        'createdAt', lm.created_at,
                        'updatedAt', lm.updated_at
                    )
                    ELSE NULL
                END
            )
            ORDER BY COALESCE(lm.created_at, '1970-01-01'::TIMESTAMPTZ) DESC
        ),
        '[]'::JSONB
    )
    INTO v_result
    FROM my_rooms mr
    LEFT JOIN direct_counterparts dc ON dc.room_id = mr.room_id
    LEFT JOIN group_member_counts gmc ON gmc.room_id = mr.room_id
    LEFT JOIN unread_counts uc ON uc.room_id = mr.room_id
    LEFT JOIN LATERAL (
        SELECT
            m.id AS message_id,
            m.room_id,
            m.sender_id,
            m.content,
            m.media_url,
            m.msg_type,
            m.is_view_once,
            m.is_opened,
            m.opened_at,
            m.reply_to_id,
            m.is_encrypted,
            COALESCE(m.encryption_version, 0) AS encryption_version,
            m.created_at,
            m.updated_at
        FROM public.messages m
        WHERE m.room_id = mr.room_id
          AND m.is_deleted = FALSE
          AND m.is_silent_deleted = FALSE
          AND m.is_control_event = FALSE
          AND NOT (m.msg_type = 'system' AND m.is_encrypted = TRUE)
          AND NOT EXISTS (
              SELECT 1 FROM public.hidden_messages hm
              WHERE hm.message_id = m.id
                AND hm.profile_id = v_user_id
          )
          AND (mr.history_cleared_at IS NULL OR m.created_at > mr.history_cleared_at)
        ORDER BY m.created_at DESC
        LIMIT 1
    ) lm ON TRUE
    LEFT JOIN me ON true;

    RETURN v_result;
END;
$$;

-- ── 7. REVOKE ALL dari PUBLIC & anon pada seluruh RPC v2 / inti yang terlewat ─
DO $$
DECLARE
  v_sig TEXT;
  v_auth_sigs TEXT[] := ARRAY[
    'public.publish_v2_prekey_bundle(text,bigint,bigint,text,text,text,text,jsonb,jsonb,jsonb)',
    'public.claim_v2_prekey_bundle(uuid)',
    'public.can_access_v2_peer_bundle(uuid,uuid)',
    'public.get_my_v2_prekey_counts()',
    'public.register_device_v2(text,text,text,text,text)',
    'public.register_device(text,text,text,text,text)',
    'public.bump_group_epoch(uuid)',
    'public.get_user_inbox()',
    'public.upgrade_group_encryption_version(uuid)',
    'public.revoke_device(text)',
    'public.cleanup_my_duplicate_devices()',
    'public.list_my_devices()',
    'public.demote_group_admin(uuid,uuid)',
    'public.disband_group(uuid)',
    'public.leave_group(uuid)',
    'public.promote_group_admin(uuid,uuid)',
    'public.remove_group_member(uuid,uuid)',
    'public.transfer_group_ownership(uuid,uuid)',
    'public.update_group_permissions(uuid,boolean,boolean,boolean)',
    'public.hide_message_for_me(uuid)',
    'public.toggle_room_mute(uuid,boolean)',
    'public.mute_room_for_hours(uuid,integer)',
    'public.update_fcm_token(text)',
    'public.set_room_disappearing_override(uuid,integer)',
    'public.search_public_profiles(text)',
    'public.update_group_info(uuid,text,text,text)',
    'public.pin_group_message(uuid,uuid)',
    'public.is_active_unexpired_guardian(uuid,uuid,text)',
    'public.mark_room_read(uuid)',
    'public.soft_delete_message(uuid)',
    'public.toggle_reaction(uuid,text)',
    'public.update_last_seen()',
    'public.get_last_seen_for(uuid)',
    'public.is_blocked_by_me(uuid)',
    'public.log_sos_event(uuid,text,jsonb)',
    'public.invite_guardian(uuid,uuid,jsonb)',
    'public.accept_guardian_invite(uuid)',
    'public.rotate_invite_token()',
    'public.preview_invite_token(text)',
    'public.redeem_invite_token(text,jsonb)',
    'public.enable_2fa(text)',
    'public.disable_2fa()',
    'public.record_login_device(text)'
  ];
  v_auth_and_srv_sigs TEXT[] := ARRAY[
    'public.hide_all_room_calls(uuid)',
    'public.transition_call_status(uuid,text,timestamp with time zone,timestamp with time zone,integer)'
  ];
BEGIN
  FOREACH v_sig IN ARRAY v_auth_sigs LOOP
    IF to_regprocedure(v_sig) IS NOT NULL THEN
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', v_sig);
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', v_sig);
    END IF;
  END LOOP;

  FOREACH v_sig IN ARRAY v_auth_and_srv_sigs LOOP
    IF to_regprocedure(v_sig) IS NOT NULL THEN
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', v_sig);
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role', v_sig);
    END IF;
  END LOOP;

  IF to_regprocedure('public.notify_push_webhook()') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.notify_push_webhook() FROM PUBLIC, anon, authenticated;
  END IF;

  IF to_regprocedure('public.guard_calls_insert_defaults()') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.guard_calls_insert_defaults() FROM PUBLIC, anon, authenticated;
  END IF;

  IF to_regprocedure('public.guard_calls_monotonic_transition()') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.guard_calls_monotonic_transition() FROM PUBLIC, anon, authenticated;
  END IF;

  IF to_regprocedure('public.enforce_room_encryption_v2()') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.enforce_room_encryption_v2() FROM PUBLIC, anon, authenticated;
  END IF;

  IF to_regprocedure('public.guard_messages_classification_immutable()') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.guard_messages_classification_immutable() FROM PUBLIC, anon, authenticated;
  END IF;
END $$;

COMMIT;
