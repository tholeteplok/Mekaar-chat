-- ==============================================================================
-- Probe SQL Live: Gelombang 1 Perbaikan Audit Protokol v2 (Migrasi 166-168)
--
-- Aman dijalankan di Supabase SQL Editor sesudah migrasi 166, 167, dan 168
-- diterapkan (seluruh mutasi uji dibungkus BEGIN ... ROLLBACK sehingga tidak
-- meninggalkan data kotor).
--
-- Skenario yang diuji:
-- 01_publish_and_claim_otk_pool      : F-1 publish & claim mengembalikan key_id + signature
-- 02_f4_stranger_claim_blocked       : F-4 pihak asing ditolak 42501
-- 03_f4_pending_chat_request_allowed : F-4 pengirim undangan pending boleh claim
-- 04_f4_blocked_user_denied          : F-4 user terblokir ditolak 42501 walau ada kontak/request
-- 05_blindspot1_epoch_bump_serial_reset : BS#1 epoch naik mengizinkan serial=1; rollback ditolak
-- 06_blindspot2_old_device_otk_purged   : BS#2 ganti device menghapus OTK tak terpakai dev lama
-- 07_f13_and_blindspot3_upgrade_gate    : F-13 + BS#3 upgrade ditolak bila ada peserta non-v2 / downgrade v1
-- 08_120_claims_pool_exhaustion_and_fallback : 2A 100 OTK habis -> 20 klaim jatuh ke last-resort fallback key
-- ==============================================================================

BEGIN;

CREATE TEMP TABLE _probe_results (
  scenario TEXT NOT NULL,
  status TEXT NOT NULL,
  detail TEXT NOT NULL
) ON COMMIT DROP;

DO $$
DECLARE
  v_alice     UUID := gen_random_uuid();
  v_bob       UUID := gen_random_uuid();
  v_stranger  UUID := gen_random_uuid();
  v_blocked   UUID := gen_random_uuid();
  v_target120 UUID := gen_random_uuid();
  v_caller120 UUID;
  v_room_id   UUID := gen_random_uuid();
  v_res            JSONB;
  v_sqlstate       TEXT;
  v_first_sqlstate TEXT;
  v_count          INT;
  v_otks_100       JSONB := '[]'::jsonb;
  v_regular_120    INT := 0;
  v_fallback_120   INT := 0;
  v_i              INT;
  v_dummy_pk TEXT := encode(convert_to(repeat('A', 32), 'UTF8'), 'base64');
  v_dummy_pq TEXT := encode(convert_to(repeat('B', 64), 'UTF8'), 'base64');
  v_dummy_sg TEXT := encode(convert_to(repeat('C', 64), 'UTF8'), 'base64');
BEGIN
  -- ── Seed 4 user di auth.users & profil sintetis (FK + NOT NULL) ────────────
  INSERT INTO auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at
  ) VALUES
    (v_alice,    'authenticated', 'authenticated', 'w1_a_' || v_alice::TEXT    || '@example.test', '', NOW(), NOW(), NOW()),
    (v_bob,      'authenticated', 'authenticated', 'w1_b_' || v_bob::TEXT      || '@example.test', '', NOW(), NOW(), NOW()),
    (v_stranger, 'authenticated', 'authenticated', 'w1_s_' || v_stranger::TEXT || '@example.test', '', NOW(), NOW(), NOW()),
    (v_blocked,  'authenticated', 'authenticated', 'w1_x_' || v_blocked::TEXT  || '@example.test', '', NOW(), NOW(), NOW())
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.profiles (id, username, email, pin_hash) VALUES
    (v_alice,    'w1_a_' || left(v_alice::TEXT, 8),    'w1_a_' || v_alice::TEXT    || '@example.test', repeat('0', 64)),
    (v_bob,      'w1_b_' || left(v_bob::TEXT, 8),      'w1_b_' || v_bob::TEXT      || '@example.test', repeat('0', 64)),
    (v_stranger, 'w1_s_' || left(v_stranger::TEXT, 8), 'w1_s_' || v_stranger::TEXT || '@example.test', repeat('0', 64)),
    (v_blocked,  'w1_x_' || left(v_blocked::TEXT, 8),  'w1_x_' || v_blocked::TEXT  || '@example.test', repeat('0', 64))
  ON CONFLICT (id) DO NOTHING;

  -- Bob registrasi perangkat v2 & publish bundle + 2 OTK bertanda tangan
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_bob, 'role', 'authenticated')::TEXT, true);
  PERFORM public.register_device_v2('dev-bob-1', NULL, 'Bob Phone 1', 'android', '2.16.6');
  PERFORM public.publish_v2_prekey_bundle(
    'dev-bob-1', 1, 5,
    v_dummy_pk, v_dummy_pk, v_dummy_pq, v_dummy_sg,
    jsonb_build_array(
      jsonb_build_object('key_id', 'otk-b1', 'public_key', v_dummy_pk, 'signature', v_dummy_sg),
      jsonb_build_object('key_id', 'otk-b2', 'public_key', v_dummy_pk, 'signature', v_dummy_sg)
    ),
    '[]'::jsonb,
    jsonb_build_object('key_id', 'fb:bob-1', 'public_key', v_dummy_pk, 'signature', v_dummy_sg)
  );

  -- ── 01: Alice & Bob kontak -> publish & claim mengembalikan key_id + signature
  INSERT INTO public.user_contacts (user_id, contact_user_id)
  VALUES (v_alice, v_bob);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_alice, 'role', 'authenticated')::TEXT, true);
  v_res := public.claim_v2_prekey_bundle(v_bob);
  IF (v_res->'olm_otk'->>'key_id') IS NOT NULL
     AND COALESCE(v_res->'olm_otk'->>'signature', '') <> ''
     AND (v_res->>'device_epoch')::BIGINT = 1 THEN
    INSERT INTO _probe_results VALUES (
      '01_publish_and_claim_otk_pool', 'PASS',
      'key_id=' || (v_res->'olm_otk'->>'key_id') || ' epoch=' || (v_res->>'device_epoch')
    );
  ELSE
    INSERT INTO _probe_results VALUES ('01_publish_and_claim_otk_pool', 'FAIL', v_res::TEXT);
  END IF;

  -- ── 02: Pihak asing ditolak 42501 oleh F-4 ─────────────────────────────────
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_bob);
    INSERT INTO _probe_results VALUES ('02_f4_stranger_claim_blocked', 'FAIL', 'should have raised 42501');
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
    INSERT INTO _probe_results VALUES (
      '02_f4_stranger_claim_blocked',
      CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
      'sqlstate=' || v_sqlstate
    );
  END;

  -- ── 03: Pengirim chat_requests pending boleh claim (sesi pertama undangan) ─
  INSERT INTO public.chat_requests (sender_id, receiver_id, invitation_note, status)
  VALUES (v_stranger, v_bob, 'probe wave1', 'pending');

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::TEXT, true);
  BEGIN
    v_res := public.claim_v2_prekey_bundle(v_bob);
    INSERT INTO _probe_results VALUES (
      '03_f4_pending_chat_request_allowed', 'PASS',
      'key_id=' || COALESCE(v_res->'olm_otk'->>'key_id', 'null')
    );
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
    INSERT INTO _probe_results VALUES ('03_f4_pending_chat_request_allowed', 'FAIL', 'sqlstate=' || v_sqlstate);
  END;

  -- ── 04: User terblokir ditolak 42501 meski memiliki kontak/request ─────────
  INSERT INTO public.user_contacts (user_id, contact_user_id)
  VALUES (v_blocked, v_bob);
  INSERT INTO public.user_blocks (blocker_id, blocked_id)
  VALUES (v_bob, v_blocked);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_blocked, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_bob);
    INSERT INTO _probe_results VALUES ('04_f4_blocked_user_denied', 'FAIL', 'should have raised 42501');
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
    INSERT INTO _probe_results VALUES (
      '04_f4_blocked_user_denied',
      CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
      'sqlstate=' || v_sqlstate
    );
  END;

  -- ── 05: BS#1 ganti device naikkan epoch -> serial reset=1 diterima; rollback ditolak
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_bob, 'role', 'authenticated')::TEXT, true);
  -- Tambah 1 OTK sisa di dev-bob-1 untuk diuji BS#2
  PERFORM public.publish_v2_prekey_bundle(
    'dev-bob-1', 1, 6,
    v_dummy_pk, v_dummy_pk, v_dummy_pq, v_dummy_sg,
    jsonb_build_array(
      jsonb_build_object('key_id', 'otk-old-leftover', 'public_key', v_dummy_pk, 'signature', v_dummy_sg)
    ),
    '[]'::jsonb
  );
  -- Rollback serial di epoch sama harus gagal 42501
  BEGIN
    PERFORM public.publish_v2_prekey_bundle(
      'dev-bob-1', 1, 2,
      v_dummy_pk, v_dummy_pk, v_dummy_pq, v_dummy_sg, '[]'::jsonb, '[]'::jsonb
    );
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;

  v_res := public.register_device_v2('dev-bob-2', NULL, 'Bob Phone 2', 'android', '2.16.6');
  PERFORM public.publish_v2_prekey_bundle(
    'dev-bob-2', (v_res->>'device_epoch')::BIGINT, 1,
    v_dummy_pk, v_dummy_pk, v_dummy_pq, v_dummy_sg,
    jsonb_build_array(
      jsonb_build_object('key_id', 'otk-b2-new', 'public_key', v_dummy_pk, 'signature', v_dummy_sg)
    ),
    '[]'::jsonb
  );

  INSERT INTO _probe_results VALUES (
    '05_blindspot1_epoch_bump_serial_reset',
    CASE WHEN v_sqlstate = '42501' AND (v_res->>'device_epoch')::BIGINT = 2 THEN 'PASS' ELSE 'FAIL' END,
    'rollback=' || v_sqlstate || ' new_epoch=' || (v_res->>'device_epoch')
  );

  -- ── 06: BS#2 OTK tak terpakai milik dev-bob-1 sudah dibersihkan ────────────
  SELECT COUNT(*)::INT INTO v_count
  FROM public.v2_one_time_prekeys
  WHERE profile_id = v_bob
    AND device_id = 'dev-bob-1'
    AND consumed_at IS NULL;

  INSERT INTO _probe_results VALUES (
    '06_blindspot2_old_device_otk_purged',
    CASE WHEN v_count = 0 THEN 'PASS' ELSE 'FAIL' END,
    'old_unconsumed_otks=' || v_count
  );

  -- ── 07: F-13 + BS#3 upgrade_room_encryption_v2 gerbang server ──────────────
  INSERT INTO public.chat_rooms (id, room_type, encryption_version)
  VALUES (v_room_id, 'normal', 0);
  INSERT INTO public.room_participants (room_id, profile_id, role) VALUES
    (v_room_id, v_alice, 'member'),
    (v_room_id, v_bob,   'member');

  -- Alice belum punya bundle v2 -> wajib ditolak 42501
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_bob, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.upgrade_room_encryption_v2(v_room_id);
    v_first_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_first_sqlstate = RETURNED_SQLSTATE;
  END;

  -- Alice daftar & publish v2 -> upgrade harus lulus
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_alice, 'role', 'authenticated')::TEXT, true);
  PERFORM public.register_device_v2('dev-alice-1', NULL, 'Alice Phone', 'android', '2.16.6');
  PERFORM public.publish_v2_prekey_bundle(
    'dev-alice-1', 1, 1,
    v_dummy_pk, v_dummy_pk, v_dummy_pq, v_dummy_sg, '[]'::jsonb, '[]'::jsonb
  );
  -- Simulasi downgrade APK v2->v1 lewat wrapper register_device lama -> harus ditolak lagi
  PERFORM public.register_device('dev-alice-1', NULL, 'Alice Phone', 'android', '2.16.6');
  BEGIN
    PERFORM public.upgrade_room_encryption_v2(v_room_id);
    INSERT INTO _probe_results VALUES ('07_f13_and_blindspot3_upgrade_gate', 'FAIL', 'downgraded v1 device allowed upgrade');
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
    IF v_sqlstate = '42501' THEN
      -- Re-publish v2 -> sekarang upgrade sukses
      PERFORM public.publish_v2_prekey_bundle(
        'dev-alice-1', 1, 2,
        v_dummy_pk, v_dummy_pk, v_dummy_pq, v_dummy_sg, '[]'::jsonb, '[]'::jsonb
      );
      v_res := public.upgrade_room_encryption_v2(v_room_id);
      INSERT INTO _probe_results VALUES (
        '07_f13_and_blindspot3_upgrade_gate',
        CASE WHEN v_first_sqlstate = '42501' AND v_sqlstate = '42501' AND (v_res->>'success')::BOOLEAN = TRUE THEN 'PASS' ELSE 'FAIL' END,
        'no_bundle=' || v_first_sqlstate || ' downgraded=' || v_sqlstate || ' after=' || (v_res->>'encryption_version')
      );
    ELSE
      INSERT INTO _probe_results VALUES ('07_f13_and_blindspot3_upgrade_gate', 'FAIL', 'no_bundle=' || v_first_sqlstate || ' downgraded=' || v_sqlstate);
    END IF;
  END;

  -- ── 08: 2A 120 klaim (100 OTK habis -> 20 klaim jatuh ke last-resort fallback)
  INSERT INTO auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at
  ) VALUES (
    v_target120, 'authenticated', 'authenticated', 'w1_t120_' || v_target120::TEXT || '@example.test', '', NOW(), NOW(), NOW()
  ) ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.profiles (id, username, email, pin_hash)
  VALUES (
    v_target120, 'w1_t_' || left(v_target120::TEXT, 8), 'w1_t120_' || v_target120::TEXT || '@example.test', repeat('0', 64)
  ) ON CONFLICT (id) DO NOTHING;

  FOR v_i IN 1..100 LOOP
    v_otks_100 := v_otks_100 || jsonb_build_array(
      jsonb_build_object(
        'key_id', 'otk-' || lpad(v_i::TEXT, 3, '0'),
        'public_key', v_dummy_pk,
        'signature', v_dummy_sg
      )
    );
  END LOOP;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_target120, 'role', 'authenticated')::TEXT, true);
  PERFORM public.register_device_v2('dev-target-120', NULL, 'Target 120', 'android', '2.16.6');
  PERFORM public.publish_v2_prekey_bundle(
    'dev-target-120', 1, 1,
    v_dummy_pk, v_dummy_pk, v_dummy_pq, v_dummy_sg,
    v_otks_100,
    '[]'::jsonb,
    jsonb_build_object('key_id', 'fb:target120', 'public_key', v_dummy_pk, 'signature', v_dummy_sg)
  );

  FOR v_i IN 1..120 LOOP
    v_caller120 := gen_random_uuid();
    INSERT INTO auth.users (
      id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at
    ) VALUES (
      v_caller120, 'authenticated', 'authenticated', 'w1_c_' || v_caller120::TEXT || '@example.test', '', NOW(), NOW(), NOW()
    ) ON CONFLICT (id) DO NOTHING;
    INSERT INTO public.profiles (id, username, email, pin_hash)
    VALUES (
      v_caller120, 'w1_c_' || left(v_caller120::TEXT, 8), 'w1_c_' || v_caller120::TEXT || '@example.test', repeat('0', 64)
    ) ON CONFLICT (id) DO NOTHING;
    INSERT INTO public.user_contacts (user_id, contact_user_id)
    VALUES (v_caller120, v_target120);

    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_caller120, 'role', 'authenticated')::TEXT, true);
    v_res := public.claim_v2_prekey_bundle(v_target120);

    IF v_i <= 100 THEN
      IF COALESCE((v_res->>'used_fallback')::BOOLEAN, FALSE) = FALSE
         AND COALESCE(v_res->'olm_otk'->>'key_id', '') <> '' THEN
        v_regular_120 := v_regular_120 + 1;
      END IF;
    ELSE
      IF COALESCE((v_res->>'used_fallback')::BOOLEAN, FALSE) = TRUE
         AND (v_res->'olm_otk'->>'key_id') = 'fb:target120'
         AND COALESCE(v_res->'olm_otk'->>'signature', '') <> '' THEN
        v_fallback_120 := v_fallback_120 + 1;
      END IF;
    END IF;
  END LOOP;

  INSERT INTO _probe_results VALUES (
    '08_120_claims_pool_exhaustion_and_fallback',
    CASE WHEN v_regular_120 = 100 AND v_fallback_120 = 20 THEN 'PASS' ELSE 'FAIL' END,
    'regular=' || v_regular_120 || ' fallback=' || v_fallback_120
  );
END $$;

SELECT scenario, status, detail
FROM _probe_results
ORDER BY scenario;

ROLLBACK;
