-- ============================================================================
-- MEKAAR 2.0 — Probe E1 KANONIS Gelombang 5 (satu-satunya versi yang sah dijalankan)
-- ============================================================================
-- Tujuan:
--   Membuktikan seluruh perilaku server Paket E1 secara non-destruktif terhadap
--   database Supabase target tanpa meninggalkan perubahan data apa pun.
--
-- Prasyarat (WAJIB, periksa sebelum menjalankan):
--   1. Migrasi 149 (149_wave5_execution_account_and_reports_hardening.sql)
--      sudah diterapkan dan live di database target. TANPA 149 live,
--      skenario FK/purge/grant/pg_cron PASTI FAIL — itu prasyarat belum
--      terpenuhi, bukan cacat produk (terbukti pada jalan 12 Des 2026).
--      Bagian 0 di bawah memeriksa prasyarat ini dan melaporkannya
--      eksplisit sebelum skenario lain dinilai.
--   1b. Migrasi 151 (purge anonim parsial, keputusan 3A), 153 (B-4 sub-first),
--      154 (B-8 penjaga cron postgres + assert keras), 155 (B-9 single-pass),
--      dan 156 (B-12 dummy bcrypt cost 10) sudah live.
--   Kanonis (12 Des 2026 penutup T-9): menggabungkan fixture revisi-2 yang
--      terbukti PASS live (pin_hash='', room_type 'normal', username dipin,
--      ON CONFLICT) + skenario anonim parsial (151) + penjaga anti-bacaan-palsu
--      + cek Bagian 0 penutup (153, 154 B-8 penjaga postgres & cron.job ketat,
--      156 dummy cost 10).
--   2. Dijalankan oleh operator (mika) di Supabase SQL Editor sebagai role
--      postgres atau service_role.
--   3. Skrip ini tidak memuat kredensial dan seluruh mutasi dibungkus dalam
--      transaksi BEGIN ... ROLLBACK.
--
-- Hasil yang diharapkan:
--   Minimal 18 baris keluaran berkolom (bagian | skenario | hasil | detail)
--   dengan hasil PASS untuk seluruh skenario (atau INFO jika hanya informasional).
--   Kegagalan satu skenario tercatat sebagai baris FAIL tanpa membatalkan
--   eksekusi skenario lain.
-- ============================================================================

BEGIN;

CREATE TEMP TABLE _probe_e1_results (
  seq SERIAL,
  bagian TEXT NOT NULL,
  skenario TEXT NOT NULL,
  hasil TEXT NOT NULL CHECK (hasil IN ('PASS', 'FAIL', 'INFO')),
  detail TEXT NOT NULL
) ON COMMIT DROP;

DO $probe$
DECLARE
  v_deltype "char";
  v_u_normal UUID := gen_random_uuid();
  v_u_peer UUID := gen_random_uuid();
  v_u_hold UUID := gen_random_uuid();
  v_u_susp UUID := gen_random_uuid();
  v_u_susp_hold UUID := gen_random_uuid();
  v_u_sos UUID := gen_random_uuid();

  v_room_normal UUID := gen_random_uuid();
  v_room_hold UUID := gen_random_uuid();
  v_room_solo_hold UUID := gen_random_uuid();

  v_msg_parent UUID := gen_random_uuid();
  v_msg_reply UUID := gen_random_uuid();
  v_msg_hold UUID := gen_random_uuid();

  v_res_normal JSONB := '{}'::jsonb;
  v_normal_deleted BOOLEAN := false;
  v_res_susp JSONB := '{}'::jsonb;
  v_verify_ok JSONB := '{}'::jsonb;
  v_verify_bad JSONB := '{}'::jsonb;

  v_reply_fk_val UUID;
  v_hold_sender UUID;
  v_hold_exists BOOLEAN;
  v_solo_room_exists BOOLEAN;

  v_rpt_old UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1'::uuid;
  v_rpt_boundary UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa4'::uuid;
  v_rpt_active UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa2'::uuid;
  v_rpt_partial_reporter_null UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa5'::uuid;
  v_rpt_partial_reported_null UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa6'::uuid;
  v_rpt_partial_boundary UUID := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa7'::uuid;
  v_purge_1 INTEGER := -1;
  v_purge_2 INTEGER := -1;
  v_audit_before INTEGER := 0;
  v_audit_after INTEGER := 0;

  v_cron_jobname TEXT;
  v_cron_schedule TEXT;
  v_cron_command TEXT;
  v_cron_active BOOLEAN;
  v_cron_username TEXT;

  v_setup_ok BOOLEAN := false;
  v_purge_fixture_ok BOOLEAN := false;
  v_def_purge TEXT;
  v_def_verify TEXT;
BEGIN
  -- --------------------------------------------------------------------------
  -- Bagian 0: Prasyarat migrasi 149, 151, 153, 154, 156 live (eksplisit)
  -- --------------------------------------------------------------------------
  BEGIN
    IF to_regprocedure('public.purge_anonymized_user_reports()') IS NOT NULL
       AND to_regprocedure('public.delete_account_atomic(uuid)') IS NOT NULL
       AND to_regprocedure('public.verify_suspended_user_password(text,text)') IS NOT NULL THEN
      INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
      VALUES ('Prasyarat', 'migrasi 149 live: fungsi E1 ada', 'PASS', 'purge_anonymized_user_reports, delete_account_atomic, verify_suspended_user_password ditemukan');
    ELSE
      INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
      VALUES ('Prasyarat', 'migrasi 149 live: fungsi E1 ada', 'FAIL', 'Fungsi E1 tidak lengkap — migrasi 149 belum live; FAIL berikutnya adalah prasyarat, bukan cacat produk');
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
    VALUES ('Prasyarat', 'migrasi 149 live: fungsi E1 ada', 'FAIL', SQLERRM);
  END;

  BEGIN
    IF to_regprocedure('public.purge_anonymized_user_reports()') IS NOT NULL THEN
      SELECT pg_get_functiondef('public.purge_anonymized_user_reports()'::regprocedure)
      INTO v_def_purge;
      IF v_def_purge ILIKE '%reporter_id IS NULL OR reported_user_id IS NULL%' THEN
        INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
        VALUES ('Prasyarat', 'migrasi 151 live: purge anonim parsial (predikat OR)', 'PASS', 'Definisi purge memuat reporter_id IS NULL OR reported_user_id IS NULL');
      ELSE
        INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
        VALUES ('Prasyarat', 'migrasi 151 live: purge anonim parsial (predikat OR)', 'FAIL', 'Predikat OR tidak ditemukan — migrasi 151 belum live; FAIL skenario parsial adalah prasyarat, bukan cacat produk');
      END IF;
    ELSE
      INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
      VALUES ('Prasyarat', 'migrasi 151 live: purge anonim parsial (predikat OR)', 'FAIL', 'Fungsi purge_anonymized_user_reports() tidak ditemukan');
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
    VALUES ('Prasyarat', 'migrasi 151 live: purge anonim parsial (predikat OR)', 'FAIL', SQLERRM);
  END;

  BEGIN
    IF to_regprocedure('public.resolve_suspended_user_by_google_sub(text)') IS NOT NULL
       AND to_regprocedure('public.purge_anonymized_user_reports()') IS NOT NULL
       AND to_regprocedure('public.verify_suspended_user_password(text,text)') IS NOT NULL THEN
      SELECT pg_get_functiondef('public.purge_anonymized_user_reports()'::regprocedure) INTO v_def_purge;
      SELECT pg_get_functiondef('public.verify_suspended_user_password(text,text)'::regprocedure) INTO v_def_verify;

      IF v_def_purge ILIKE '%session_user IN (%postgres%'
         AND position('$2a$10$' IN v_def_verify) > 0
         AND position('$2a$06$' IN v_def_verify) = 0 THEN
        INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
        VALUES ('Prasyarat', 'migrasi 153/154/156 live: sub-first, penjaga cron B-8, & dummy cost 10', 'PASS', 'resolve_suspended_user_by_google_sub, penjaga postgres pada purge, & dummy salt $2a$10$ terverifikasi');
      ELSE
        INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
        VALUES ('Prasyarat', 'migrasi 153/154/156 live: sub-first, penjaga cron B-8, & dummy cost 10', 'FAIL', 'Penjaga cron B-8 (154) atau dummy salt $2a$10$ (156) belum aktif');
      END IF;
    ELSE
      INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
      VALUES ('Prasyarat', 'migrasi 153/154/156 live: sub-first, penjaga cron B-8, & dummy cost 10', 'FAIL', 'resolve_suspended_user_by_google_sub(text) / fungsi penutup belum ditemukan (153-156)');
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
    VALUES ('Prasyarat', 'migrasi 153/154/156 live: sub-first, penjaga cron B-8, & dummy cost 10', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- Bagian 1: Skema FK reply_to_id
  -- --------------------------------------------------------------------------
  BEGIN
    SELECT c.confdeltype
    INTO v_deltype
    FROM pg_constraint c
    JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = ANY(c.conkey)
    WHERE c.conrelid = 'public.messages'::regclass
      AND c.contype = 'f'
      AND a.attname = 'reply_to_id';

    IF v_deltype = 'n' THEN
      INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
      VALUES ('FK', 'FK reply_to_id SET NULL', 'PASS', 'confdeltype=n (ON DELETE SET NULL)');
    ELSE
      INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
      VALUES ('FK', 'FK reply_to_id SET NULL', 'FAIL', format('confdeltype=%s, diharapkan n', COALESCE(v_deltype::text, '<null>')));
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
    VALUES ('FK', 'FK reply_to_id SET NULL', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- Persiapan data uji dummy di dalam transaksi ROLLBACK
  -- --------------------------------------------------------------------------
  BEGIN
    INSERT INTO auth.users (id, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
    VALUES
      (v_u_normal,    'probe_e1_normal@mekaar.test',    extensions.crypt('PassNormal123!', extensions.gen_salt('bf')), now(), '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, now(), now()),
      (v_u_peer,      'probe_e1_peer@mekaar.test',      extensions.crypt('PassPeer123!', extensions.gen_salt('bf')),   now(), '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, now(), now()),
      (v_u_hold,      'probe_e1_hold@mekaar.test',      extensions.crypt('PassHold123!', extensions.gen_salt('bf')),   now(), '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, now(), now()),
      (v_u_susp,      'probe_e1_susp@mekaar.test',      extensions.crypt('PassSusp123!', extensions.gen_salt('bf')),   now(), '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, now(), now()),
      (v_u_susp_hold, 'probe_e1_susp_hold@mekaar.test', extensions.crypt('PassSuspHold1!', extensions.gen_salt('bf')), now(), '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, now(), now()),
      (v_u_sos,       'probe_e1_sos@mekaar.test',       extensions.crypt('PassSos123!', extensions.gen_salt('bf')),    now(), '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, now(), now())
    ON CONFLICT (id) DO NOTHING;

    INSERT INTO public.profiles (id, username, email, pin_hash, legal_hold_active, is_suspended)
    VALUES
      (v_u_normal,    'probe_e1_normal',    'probe_e1_normal@mekaar.test',    '', false, false),
      (v_u_peer,      'probe_e1_peer',      'probe_e1_peer@mekaar.test',      '', false, false),
      (v_u_hold,      'probe_e1_hold',      'probe_e1_hold@mekaar.test',      '', true,  false),
      (v_u_susp,      'probe_e1_susp',      'probe_e1_susp@mekaar.test',      '', false, true),
      (v_u_susp_hold, 'probe_e1_susp_hold', 'probe_e1_susp_hold@mekaar.test', '', true,  true),
      (v_u_sos,       'probe_e1_sos',       'probe_e1_sos@mekaar.test',       '', false, false)
    ON CONFLICT (id) DO UPDATE
      SET username = EXCLUDED.username,
          pin_hash = EXCLUDED.pin_hash,
          legal_hold_active = EXCLUDED.legal_hold_active,
          is_suspended = EXCLUDED.is_suspended,
          email = EXCLUDED.email;

    INSERT INTO public.chat_rooms (id, room_type, created_by)
    VALUES
      (v_room_normal,    'normal', v_u_normal),
      (v_room_hold,      'normal', v_u_normal),
      (v_room_solo_hold, 'group',  v_u_normal);

    INSERT INTO public.room_participants (room_id, profile_id, role)
    VALUES
      (v_room_normal,    v_u_normal, 'member'),
      (v_room_normal,    v_u_peer,   'member'),
      (v_room_hold,      v_u_normal, 'member'),
      (v_room_hold,      v_u_hold,   'member'),
      (v_room_solo_hold, v_u_normal, 'owner'),
      (v_room_solo_hold, v_u_hold,   'member');

    -- Simulasikan peserta legal hold sudah keluar (soft-deleted) dari grup solo
    UPDATE public.room_participants
    SET deleted_at = now()
    WHERE room_id = v_room_solo_hold AND profile_id = v_u_hold;

    INSERT INTO public.messages (id, room_id, sender_id, content, media_url, msg_type)
    VALUES
      (v_msg_parent, v_room_normal, v_u_normal, 'Pesan normal dg media', 'https://example.supabase.co/storage/v1/object/public/chat-media/blobs/11111111-1111-1111-1111-111111111111.bin', 'image'),
      (v_msg_reply,  v_room_normal, v_u_peer,   'Balasan lawan bicara', NULL, 'text'),
      (v_msg_hold,   v_room_hold,   v_u_normal, 'Pesan di room hold',    'https://example.supabase.co/storage/v1/object/public/chat-media/blobs/22222222-2222-2222-2222-222222222222.bin', 'image');

    UPDATE public.messages SET reply_to_id = v_msg_parent WHERE id = v_msg_reply;

    INSERT INTO public.sos_sessions (id, user_id, started_at, status)
    VALUES (gen_random_uuid(), v_u_sos, now(), 'active');

    v_setup_ok := true;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results (bagian, skenario, hasil, detail)
    VALUES ('Setup', 'setup fixture uji E1', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- Eksekusi hapus akun normal (dasar untuk beberapa asersi)
  -- --------------------------------------------------------------------------
  IF v_setup_ok THEN
    BEGIN
      v_res_normal := public.delete_account_atomic(v_u_normal);
      v_normal_deleted := COALESCE((v_res_normal->>'deleted')::boolean, false);
    EXCEPTION WHEN OTHERS THEN
      v_res_normal := jsonb_build_object('error', SQLERRM);
      v_normal_deleted := false;
    END;
  END IF;

  -- --------------------------------------------------------------------------
  -- Bagian 2: Hapus akun normal (pesan pengirim, balasan lawan, hold, room solo)
  -- --------------------------------------------------------------------------
  BEGIN
    IF NOT v_setup_ok THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Hapus Akun Normal', 'hapus akun normal: pesan pengirim hilang', 'FAIL', 'Setup fixture gagal');
    ELSIF NOT v_normal_deleted THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Hapus Akun Normal', 'hapus akun normal: pesan pengirim hilang', 'FAIL', format('delete_account_atomic gagal: %s', v_res_normal));
    ELSIF EXISTS (SELECT 1 FROM public.messages WHERE id = v_msg_parent) THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Hapus Akun Normal', 'hapus akun normal: pesan pengirim hilang', 'FAIL', 'Pesan non-hold v_msg_parent masih ada di public.messages');
    ELSIF NOT (COALESCE(v_res_normal->'purge_media_paths', '[]'::jsonb) ? 'blobs/11111111-1111-1111-1111-111111111111.bin') THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Hapus Akun Normal', 'hapus akun normal: pesan pengirim hilang', 'FAIL', format('Media non-hold tidak masuk purge_media_paths: %s', v_res_normal));
    ELSE
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Hapus Akun Normal', 'hapus akun normal: pesan pengirim hilang', 'PASS', format('deleted_messages_count=%s, media non-hold masuk purge_media_paths', v_res_normal->>'deleted_messages_count'));
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Hapus Akun Normal', 'hapus akun normal: pesan pengirim hilang', 'FAIL', SQLERRM);
  END;

  BEGIN
    IF NOT v_setup_ok OR NOT v_normal_deleted THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Hapus Akun Normal', 'hapus akun normal: balasan lawan tetap ada dan reply_to_id NULL', 'FAIL', 'Prasyarat hapus akun normal gagal');
    ELSE
      SELECT reply_to_id INTO v_reply_fk_val FROM public.messages WHERE id = v_msg_reply;
      IF NOT FOUND THEN
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Hapus Akun Normal', 'hapus akun normal: balasan lawan tetap ada dan reply_to_id NULL', 'FAIL', 'Baris balasan lawan bicara ikut terhapus');
      ELSIF v_reply_fk_val IS NOT NULL THEN
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Hapus Akun Normal', 'hapus akun normal: balasan lawan tetap ada dan reply_to_id NULL', 'FAIL', format('reply_to_id masih bernilai %s', v_reply_fk_val));
      ELSE
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Hapus Akun Normal', 'hapus akun normal: balasan lawan tetap ada dan reply_to_id NULL', 'PASS', 'Baris balasan lawan tetap ada dan reply_to_id=NULL');
      END IF;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Hapus Akun Normal', 'hapus akun normal: balasan lawan tetap ada dan reply_to_id NULL', 'FAIL', SQLERRM);
  END;

  BEGIN
    IF NOT v_setup_ok OR NOT v_normal_deleted THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Legal Hold', 'legal hold peserta lain: pesan ber-hold bertahan, sender_id NULL, media tidak masuk purge_media_paths', 'FAIL', 'Prasyarat hapus akun normal gagal');
    ELSE
      SELECT sender_id INTO v_hold_sender FROM public.messages WHERE id = v_msg_hold;
      v_hold_exists := FOUND;
      IF NOT v_hold_exists THEN
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Legal Hold', 'legal hold peserta lain: pesan ber-hold bertahan, sender_id NULL, media tidak masuk purge_media_paths', 'FAIL', 'Pesan di room legal hold ikut terhapus');
      ELSIF v_hold_sender IS NOT NULL THEN
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Legal Hold', 'legal hold peserta lain: pesan ber-hold bertahan, sender_id NULL, media tidak masuk purge_media_paths', 'FAIL', format('sender_id tidak menjadi NULL (%s)', v_hold_sender));
      ELSIF COALESCE(v_res_normal->'purge_media_paths', '[]'::jsonb) ? 'blobs/22222222-2222-2222-2222-222222222222.bin' THEN
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Legal Hold', 'legal hold peserta lain: pesan ber-hold bertahan, sender_id NULL, media tidak masuk purge_media_paths', 'FAIL', 'Media di room legal hold bocor ke purge_media_paths');
      ELSE
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Legal Hold', 'legal hold peserta lain: pesan ber-hold bertahan, sender_id NULL, media tidak masuk purge_media_paths', 'PASS', format('preserved_hold_messages_count=%s, sender_id=NULL, media aman', v_res_normal->>'preserved_hold_messages_count'));
      END IF;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Legal Hold', 'legal hold peserta lain: pesan ber-hold bertahan, sender_id NULL, media tidak masuk purge_media_paths', 'FAIL', SQLERRM);
  END;

  BEGIN
    IF NOT v_setup_ok THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Legal Hold', 'akun ber-legal-hold ditolak LEGAL_HOLD_BLOCKED', 'FAIL', 'Setup fixture gagal');
    ELSE
      BEGIN
        PERFORM public.delete_account_atomic(v_u_hold);
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Legal Hold', 'akun ber-legal-hold ditolak LEGAL_HOLD_BLOCKED', 'FAIL', 'delete_account_atomic berhasil padahal legal_hold_active=true');
      EXCEPTION WHEN OTHERS THEN
        IF SQLERRM LIKE '%LEGAL_HOLD_BLOCKED%' THEN
          INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Legal Hold', 'akun ber-legal-hold ditolak LEGAL_HOLD_BLOCKED', 'PASS', SQLERRM);
        ELSE
          INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Legal Hold', 'akun ber-legal-hold ditolak LEGAL_HOLD_BLOCKED', 'FAIL', format('Error berbeda: %s', SQLERRM));
        END IF;
      END;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Legal Hold', 'akun ber-legal-hold ditolak LEGAL_HOLD_BLOCKED', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- Bagian 3: Akun tersuspensi & SOS aktif
  -- --------------------------------------------------------------------------
  BEGIN
    IF NOT v_setup_ok THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Akun Tersuspensi', 'akun tersuspensi tanpa hold berhasil dihapus', 'FAIL', 'Setup fixture gagal');
    ELSE
      v_verify_ok := public.verify_suspended_user_password('probe_e1_susp', 'PassSusp123!');
      v_verify_bad := public.verify_suspended_user_password('probe_e1_susp', 'Salah!');
      v_res_susp := public.delete_account_atomic(v_u_susp);

      IF COALESCE((v_verify_ok->>'valid')::boolean, false) IS NOT TRUE
         OR COALESCE((v_verify_bad->>'valid')::boolean, false) IS TRUE THEN
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Akun Tersuspensi', 'akun tersuspensi tanpa hold berhasil dihapus', 'FAIL', format('verify_suspended_user_password tidak sesuai: ok=%s bad=%s', v_verify_ok, v_verify_bad));
      ELSIF COALESCE((v_res_susp->>'deleted')::boolean, false) IS NOT TRUE THEN
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Akun Tersuspensi', 'akun tersuspensi tanpa hold berhasil dihapus', 'FAIL', format('delete_account_atomic gagal: %s', v_res_susp));
      ELSE
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Akun Tersuspensi', 'akun tersuspensi tanpa hold berhasil dihapus', 'PASS', format('verify=valid, deleted=true (%s)', v_res_susp));
      END IF;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Akun Tersuspensi', 'akun tersuspensi tanpa hold berhasil dihapus', 'FAIL', SQLERRM);
  END;

  BEGIN
    IF NOT v_setup_ok THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Akun Tersuspensi', 'akun tersuspensi dengan legal hold ditolak LEGAL_HOLD_BLOCKED', 'FAIL', 'Setup fixture gagal');
    ELSE
      BEGIN
        PERFORM public.delete_account_atomic(v_u_susp_hold);
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Akun Tersuspensi', 'akun tersuspensi dengan legal hold ditolak LEGAL_HOLD_BLOCKED', 'FAIL', 'Akun tersuspensi ber-legal-hold berhasil dihapus');
      EXCEPTION WHEN OTHERS THEN
        IF SQLERRM LIKE '%LEGAL_HOLD_BLOCKED%' THEN
          INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Akun Tersuspensi', 'akun tersuspensi dengan legal hold ditolak LEGAL_HOLD_BLOCKED', 'PASS', SQLERRM);
        ELSE
          INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Akun Tersuspensi', 'akun tersuspensi dengan legal hold ditolak LEGAL_HOLD_BLOCKED', 'FAIL', format('Error berbeda: %s', SQLERRM));
        END IF;
      END;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Akun Tersuspensi', 'akun tersuspensi dengan legal hold ditolak LEGAL_HOLD_BLOCKED', 'FAIL', SQLERRM);
  END;

  BEGIN
    IF NOT v_setup_ok THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'SOS Aktif', 'akun dengan SOS aktif ditolak ACTIVE_SOS_BLOCKED', 'FAIL', 'Setup fixture gagal');
    ELSE
      BEGIN
        PERFORM public.delete_account_atomic(v_u_sos);
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'SOS Aktif', 'akun dengan SOS aktif ditolak ACTIVE_SOS_BLOCKED', 'FAIL', 'Akun dengan SOS aktif berhasil dihapus');
      EXCEPTION WHEN OTHERS THEN
        IF SQLERRM LIKE '%ACTIVE_SOS_BLOCKED%' THEN
          INSERT INTO _probe_e1_results VALUES (DEFAULT, 'SOS Aktif', 'akun dengan SOS aktif ditolak ACTIVE_SOS_BLOCKED', 'PASS', SQLERRM);
        ELSE
          INSERT INTO _probe_e1_results VALUES (DEFAULT, 'SOS Aktif', 'akun dengan SOS aktif ditolak ACTIVE_SOS_BLOCKED', 'FAIL', format('Error berbeda: %s', SQLERRM));
        END IF;
      END;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'SOS Aktif', 'akun dengan SOS aktif ditolak ACTIVE_SOS_BLOCKED', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- Bagian 4: Room grup solo peserta ber-hold
  -- --------------------------------------------------------------------------
  BEGIN
    IF NOT v_setup_ok OR NOT v_normal_deleted THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Room Solo', 'room grup solo peserta ber-hold tidak dihancurkan', 'FAIL', 'Prasyarat hapus akun normal gagal');
    ELSE
      SELECT EXISTS (SELECT 1 FROM public.chat_rooms WHERE id = v_room_solo_hold)
      INTO v_solo_room_exists;
      IF v_solo_room_exists THEN
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Room Solo', 'room grup solo peserta ber-hold tidak dihancurkan', 'PASS', 'Room solo dengan eks peserta legal_hold_active tetap dipertahankan');
      ELSE
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Room Solo', 'room grup solo peserta ber-hold tidak dihancurkan', 'FAIL', 'Solo room dengan peserta legal_hold_active ikut terhapus');
      END IF;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Room Solo', 'room grup solo peserta ber-hold tidak dihancurkan', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- Bagian 5: Purge laporan & admin_audit_logs (149 + 151: salah satu FK NULL)
  -- --------------------------------------------------------------------------
  BEGIN
    SELECT COUNT(*)::INTEGER INTO v_audit_before FROM public.admin_audit_logs;

    INSERT INTO public.user_reports (id, reporter_id, reported_user_id, category, reason, status, created_at)
    VALUES
      (v_rpt_old,                   NULL,     NULL,     'other', 'Teranonimkan > 12 bln',           'resolved', now() - INTERVAL '13 months'),
      (v_rpt_boundary,              NULL,     NULL,     'other', 'Teranonimkan 12 bln kurang 1 hr', 'resolved', now() - INTERVAL '12 months' + INTERVAL '1 day'),
      (v_rpt_partial_reporter_null, NULL,     v_u_peer, 'other', 'Parsial pelapor NULL > 12 bln',    'pending',  now() - INTERVAL '13 months'),
      (v_rpt_partial_reported_null, v_u_peer, NULL,     'other', 'Parsial terlapor NULL > 12 bln',   'pending',  now() - INTERVAL '13 months'),
      (v_rpt_partial_boundary,      NULL,     v_u_peer, 'other', 'Parsial 12 bln kurang 1 hr',       'pending',  now() - INTERVAL '12 months' + INTERVAL '1 day'),
      (v_rpt_active,                v_u_peer, v_u_hold, 'other', 'Dua pengguna aktif > 12 bln',      'pending',  now() - INTERVAL '14 months')
    ON CONFLICT (id) DO UPDATE
      SET reporter_id = EXCLUDED.reporter_id,
          reported_user_id = EXCLUDED.reported_user_id,
          category = EXCLUDED.category,
          reason = EXCLUDED.reason,
          status = EXCLUDED.status,
          created_at = EXCLUDED.created_at;

    v_purge_fixture_ok := true;

    v_purge_1 := public.purge_anonymized_user_reports();
    v_purge_2 := public.purge_anonymized_user_reports();

    SELECT COUNT(*)::INTEGER INTO v_audit_after FROM public.admin_audit_logs;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: teranonimkan >12 bulan terhapus', 'FAIL', SQLERRM);
  END;

  IF v_purge_1 >= 0 THEN
    BEGIN
      IF NOT EXISTS (SELECT 1 FROM public.user_reports WHERE id = v_rpt_old) THEN
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: teranonimkan >12 bulan terhapus', 'PASS', format('Laporan 13 bulan terhapus (total purged putaran 1=%s)', v_purge_1));
      ELSE
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: teranonimkan >12 bulan terhapus', 'FAIL', 'Laporan teranonimkan 13 bulan masih ada');
      END IF;
    EXCEPTION WHEN OTHERS THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: teranonimkan >12 bulan terhapus', 'FAIL', SQLERRM);
    END;
  END IF;

  BEGIN
    IF NOT v_purge_fixture_ok THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: anonim parsial >12 bulan terhapus', 'FAIL', 'Fixture purge tidak ter-insert (lihat FAIL purge >12 bulan); baris tidak ada bukan karena ter-purge — BUKAN bukti migrasi 151');
    ELSIF NOT EXISTS (SELECT 1 FROM public.user_reports WHERE id = v_rpt_partial_reporter_null)
        AND NOT EXISTS (SELECT 1 FROM public.user_reports WHERE id = v_rpt_partial_reported_null) THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: anonim parsial >12 bulan terhapus', 'PASS', 'Kedua arah anonim parsial (pelapor NULL & terlapor NULL) ter-purge');
    ELSE
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: anonim parsial >12 bulan terhapus', 'FAIL', 'Salah satu atau kedua laporan anonim parsial >12 bln masih tersisa (periksa prasyarat 151)');
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: anonim parsial >12 bulan terhapus', 'FAIL', SQLERRM);
  END;

  BEGIN
    IF NOT v_purge_fixture_ok THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: teranonimkan 12 bulan kurang satu hari selamat', 'FAIL', 'Fixture purge tidak ter-insert (lihat FAIL purge >12 bulan); baris tidak ada bukan karena terhapus');
    ELSIF EXISTS (SELECT 1 FROM public.user_reports WHERE id = v_rpt_boundary)
        AND EXISTS (SELECT 1 FROM public.user_reports WHERE id = v_rpt_partial_boundary) THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: teranonimkan 12 bulan kurang satu hari selamat', 'PASS', 'Laporan penuh & parsial 12 bulan kurang 1 hari dipertahankan');
    ELSE
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: teranonimkan 12 bulan kurang satu hari selamat', 'FAIL', 'Laporan 12 bulan kurang 1 hari ikut terhapus');
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: teranonimkan 12 bulan kurang satu hari selamat', 'FAIL', SQLERRM);
  END;

  BEGIN
    IF NOT v_purge_fixture_ok THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: belum teranonimkan >12 bulan selamat', 'FAIL', 'Fixture purge tidak ter-insert (lihat FAIL purge >12 bulan); baris tidak ada bukan karena terhapus');
    ELSIF EXISTS (SELECT 1 FROM public.user_reports WHERE id = v_rpt_active) THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: belum teranonimkan >12 bulan selamat', 'PASS', 'Laporan dua pengguna aktif 14 bln dipertahankan');
    ELSE
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: belum teranonimkan >12 bulan selamat', 'FAIL', 'Laporan dua pengguna aktif ikut terhapus');
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan: belum teranonimkan >12 bulan selamat', 'FAIL', SQLERRM);
  END;

  BEGIN
    IF v_purge_fixture_ok AND v_purge_1 >= 3 AND v_purge_2 = 0
       AND EXISTS (SELECT 1 FROM public.user_reports WHERE id = v_rpt_boundary)
       AND EXISTS (SELECT 1 FROM public.user_reports WHERE id = v_rpt_partial_boundary)
       AND EXISTS (SELECT 1 FROM public.user_reports WHERE id = v_rpt_active)
       AND NOT EXISTS (SELECT 1 FROM public.user_reports WHERE id = v_rpt_old)
       AND NOT EXISTS (SELECT 1 FROM public.user_reports WHERE id = v_rpt_partial_reporter_null)
       AND NOT EXISTS (SELECT 1 FROM public.user_reports WHERE id = v_rpt_partial_reported_null) THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan dua kali: hasil akhir sama', 'PASS', format('putaran1=%s, putaran2=%s (idempoten)', v_purge_1, v_purge_2));
    ELSE
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan dua kali: hasil akhir sama', 'FAIL', format('putaran1=%s, putaran2=%s tidak idempoten', v_purge_1, v_purge_2));
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Purge Laporan', 'purge laporan dua kali: hasil akhir sama', 'FAIL', SQLERRM);
  END;

  BEGIN
    IF NOT v_purge_fixture_ok OR v_purge_1 < 0 THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Audit Logs', 'purge tidak menyentuh admin_audit_logs', 'FAIL', 'Prasyarat eksekusi purge gagal — tidak boleh PASS palsu dari perbandingan 0=0');
    ELSIF v_audit_before = v_audit_after THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Audit Logs', 'purge tidak menyentuh admin_audit_logs', 'PASS', format('count sebelum=%s, sesudah=%s', v_audit_before, v_audit_after));
    ELSE
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Audit Logs', 'purge tidak menyentuh admin_audit_logs', 'FAIL', format('count berubah: sebelum=%s, sesudah=%s', v_audit_before, v_audit_after));
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Audit Logs', 'purge tidak menyentuh admin_audit_logs', 'FAIL', SQLERRM);
  END;

  -- --------------------------------------------------------------------------
  -- Bagian 6: Keamanan GRANT & Job pg_cron (ketat T-1 & T-2)
  -- --------------------------------------------------------------------------
  BEGIN
    IF has_function_privilege('anon', 'public.delete_account_atomic(uuid)', 'EXECUTE')
       OR has_function_privilege('authenticated', 'public.delete_account_atomic(uuid)', 'EXECUTE')
       OR has_function_privilege('anon', 'public.purge_anonymized_user_reports()', 'EXECUTE')
       OR has_function_privilege('authenticated', 'public.purge_anonymized_user_reports()', 'EXECUTE')
       OR has_function_privilege('anon', 'public.verify_suspended_user_password(text, text)', 'EXECUTE')
       OR has_function_privilege('authenticated', 'public.verify_suspended_user_password(text, text)', 'EXECUTE')
       OR has_function_privilege('anon', 'public.resolve_suspended_user_by_email(text)', 'EXECUTE')
       OR has_function_privilege('authenticated', 'public.resolve_suspended_user_by_email(text)', 'EXECUTE')
       OR has_function_privilege('anon', 'public.resolve_suspended_user_by_google_sub(text)', 'EXECUTE')
       OR has_function_privilege('authenticated', 'public.resolve_suspended_user_by_google_sub(text)', 'EXECUTE') THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Keamanan Grant', 'grant: anon dan authenticated ditolak, service_role diizinkan memanggil RPC E1 & purge', 'FAIL', 'Terdapat privilege EXECUTE bocor ke anon/authenticated');
    ELSIF NOT has_function_privilege('service_role', 'public.delete_account_atomic(uuid)', 'EXECUTE')
       OR NOT has_function_privilege('service_role', 'public.purge_anonymized_user_reports()', 'EXECUTE')
       OR NOT has_function_privilege('service_role', 'public.verify_suspended_user_password(text, text)', 'EXECUTE')
       OR NOT has_function_privilege('service_role', 'public.resolve_suspended_user_by_email(text)', 'EXECUTE')
       OR NOT has_function_privilege('service_role', 'public.resolve_suspended_user_by_google_sub(text)', 'EXECUTE') THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Keamanan Grant', 'grant: anon dan authenticated ditolak, service_role diizinkan memanggil RPC E1 & purge', 'FAIL', 'service_role kehilangan EXECUTE pada satu atau lebih RPC E1 / purge');
    ELSE
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Keamanan Grant', 'grant: anon dan authenticated ditolak, service_role diizinkan memanggil RPC E1 & purge', 'PASS', 'anon=false, authenticated=false, service_role=true pada seluruh RPC E1, T-1 sub-first, & purge');
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'Keamanan Grant', 'grant: anon dan authenticated ditolak, service_role diizinkan memanggil RPC E1 & purge', 'FAIL', SQLERRM);
  END;

  BEGIN
    IF to_regclass('cron.job') IS NULL THEN
      INSERT INTO _probe_e1_results VALUES (DEFAULT, 'pg_cron', 'pg_cron: job purge laporan terjadwal, aktif, jadwal 30 3 * * *, perintah & username kanonis', 'FAIL', 'Tabel cron.job tidak tersedia di instance ini');
    ELSE
      SELECT jobname, schedule, command, active, username
      INTO v_cron_jobname, v_cron_schedule, v_cron_command, v_cron_active, v_cron_username
      FROM cron.job
      WHERE jobname = 'purge_anonymized_user_reports_job'
      LIMIT 1;

      IF NOT FOUND THEN
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'pg_cron', 'pg_cron: job purge laporan terjadwal, aktif, jadwal 30 3 * * *, perintah & username kanonis', 'FAIL', 'Job purge_anonymized_user_reports_job tidak ditemukan di cron.job');
      ELSIF COALESCE(v_cron_active, false) IS NOT TRUE
         OR trim(COALESCE(v_cron_schedule, '')) <> '30 3 * * *'
         OR trim(COALESCE(v_cron_command, '')) <> 'SELECT public.purge_anonymized_user_reports();'
         OR COALESCE(v_cron_username, '') NOT IN ('postgres', 'supabase_admin') THEN
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'pg_cron', 'pg_cron: job purge laporan terjadwal, aktif, jadwal 30 3 * * *, perintah & username kanonis', 'FAIL', format('job=%s, schedule=%s, command=%s, active=%s, username=%s', v_cron_jobname, v_cron_schedule, v_cron_command, v_cron_active, v_cron_username));
      ELSE
        INSERT INTO _probe_e1_results VALUES (DEFAULT, 'pg_cron', 'pg_cron: job purge laporan terjadwal, aktif, jadwal 30 3 * * *, perintah & username kanonis', 'PASS', format('job=%s, schedule=%s, command=%s, active=%s, username=%s', v_cron_jobname, v_cron_schedule, v_cron_command, v_cron_active, v_cron_username));
      END IF;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _probe_e1_results VALUES (DEFAULT, 'pg_cron', 'pg_cron: job purge laporan terjadwal, aktif, jadwal 30 3 * * *, perintah & username kanonis', 'FAIL', SQLERRM);
  END;
END;
$probe$;

SELECT bagian, skenario, hasil, detail
FROM _probe_e1_results
ORDER BY seq;

ROLLBACK;
