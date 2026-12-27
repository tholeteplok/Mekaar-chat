-- ==============================================================================
-- Migration 196: F-10 — Validasi Bentuk Pesan, Tombstone, & Immutabilitas
--                Klasifikasi pada public.messages
--
-- Basis: definisi terakhir enforce_room_encryption_v2() di migrasi 174,
--        preseden bypass tepercaya migrasi 147 (legal hold),
--        preseden trigger SECURITY INVOKER migrasi 140 (guardians).
--
-- Cakupan:
-- 1. Mengganti enforce_room_encryption_v2() secara utuh:
--    - Dipasang pada BEFORE INSERT OR UPDATE OF kolom bentuk/klasifikasi.
--    - Room tidak ditemukan DITOLAK (bukan fail-open).
--    - is_control_event = TRUE hanya sah bila msg_type = 'system' AND is_encrypted = TRUE.
--    - msg_type = 'system' oleh jalur terautentikasi wajib is_encrypted = TRUE di semua room.
--    - Room v2+: is_encrypted = TRUE & encryption_version >= room.encryption_version.
--    - Grup v1+: is_encrypted = TRUE.
--    - Room < 2: messages.encryption_version < 2 (cegah penyamaran v2 di room v1/legacy).
--    - Tombstone pada INSERT hanya sah bila content null/kosong & media_url null.
--    - Tombstone pada UPDATE mengizinkan scrub kosong maupun pelestarian bukti Guardian
--      (migrasi 124: content & media_url tidak berubah), menolak isi baru non-kosong.
--    - Pengecualian administratif hanya untuk service_role atau
--      (auth.uid() IS NULL AND session_user IN ('postgres', 'supabase_admin')).
-- 2. Menambah guard_messages_classification_immutable() (SECURITY INVOKER):
--    - Memblokir perubahan langsung oleh authenticated/anon pada 7 kolom klasifikasi:
--      room_id, sender_id, msg_type, is_encrypted, encryption_version,
--      is_control_event, created_at (SQLSTATE 42501).
-- 3. Tidak melakukan backfill, penghapusan, atau reklasifikasi baris lama.
-- ==============================================================================

BEGIN;

-- ── 1. Trigger validasi bentuk pesan (BEFORE INSERT OR UPDATE OF ...) ────────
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
  -- Jalur tepercaya service_role / sesi pemilik DB (preseden migrasi 147)
  IF COALESCE(auth.role(), '') = 'service_role'
     OR (auth.uid() IS NULL AND session_user IN ('postgres', 'supabase_admin')) THEN
    RETURN NEW;
  END IF;

  -- Room wajib ditemukan (fail-closed, bukan fail-open)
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

  -- Bentuk event kontrol & pesan system wajib terenkripsi di semua room
  IF v_is_control AND (v_msg_type <> 'system' OR NOT v_is_encrypted) THEN
    RAISE EXCEPTION 'is_control_event hanya sah untuk msg_type=system dengan is_encrypted=true.'
      USING ERRCODE = '42501';
  END IF;

  IF v_msg_type = 'system' AND NOT v_is_encrypted THEN
    RAISE EXCEPTION 'Pesan msg_type=system plaintext ditolak.'
      USING ERRCODE = '42501';
  END IF;

  -- Cegah klien menyamar sebagai encryption_version >= 2 di room v1/legacy
  IF v_room_enc_ver < 2 AND v_msg_enc_ver >= 2 THEN
    RAISE EXCEPTION 'encryption_version % tidak sah untuk room versi %.',
      v_msg_enc_ver, v_room_enc_ver
      USING ERRCODE = '42501';
  END IF;

  -- Tombstone tidak lagi menjadi bypass bebas
  IF v_is_tombstone THEN
    IF TG_OP = 'INSERT' THEN
      IF COALESCE(NEW.content, '') <> '' OR NEW.media_url IS NOT NULL THEN
        RAISE EXCEPTION 'Insert tombstone wajib memiliki content kosong dan media_url NULL.'
          USING ERRCODE = '42501';
      END IF;
      RETURN NEW;
    ELSE
      -- UPDATE: izinkan scrub kosong (non-Guardian) atau pelestarian bukti Guardian (migrasi 124)
      IF (COALESCE(NEW.content, '') = '' AND NEW.media_url IS NULL)
         OR (NEW.content IS NOT DISTINCT FROM OLD.content
             AND NEW.media_url IS NOT DISTINCT FROM OLD.media_url) THEN
        RETURN NEW;
      END IF;
      RAISE EXCEPTION 'Update tombstone tidak boleh menulis content atau media_url baru.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  -- Grup v1+: tolak pesan tidak terenkripsi
  IF v_room_type = 'group' AND v_room_enc_ver >= 1 THEN
    IF NOT v_is_encrypted THEN
      RAISE EXCEPTION 'Pesan tidak terenkripsi ditolak pada grup E2EE (v1+).'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  -- Room v2+ (1:1, guardian, maupun grup): tolak plaintext & cegah downgrade (D-8 A)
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

REVOKE ALL ON FUNCTION public.enforce_room_encryption_v2() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_enforce_group_v1_encryption ON public.messages;
DROP TRIGGER IF EXISTS trg_enforce_room_encryption_v2 ON public.messages;
CREATE TRIGGER trg_enforce_room_encryption_v2
  BEFORE INSERT OR UPDATE OF
    room_id, sender_id, msg_type, content, media_url,
    is_encrypted, encryption_version, is_control_event,
    is_deleted, is_silent_deleted
  ON public.messages
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_room_encryption_v2();

-- ── 2. Guard immutabilitas klasifikasi (SECURITY INVOKER, preseden 140) ──────
CREATE OR REPLACE FUNCTION public.guard_messages_classification_immutable()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF current_user IN ('authenticated', 'anon') THEN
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

REVOKE ALL ON FUNCTION public.guard_messages_classification_immutable() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_messages_classification_immutable ON public.messages;
CREATE TRIGGER trg_guard_messages_classification_immutable
  BEFORE UPDATE ON public.messages
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_messages_classification_immutable();

COMMIT;
