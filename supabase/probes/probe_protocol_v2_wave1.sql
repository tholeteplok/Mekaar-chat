-- ==============================================================================
-- Probe SQL Live: Gelombang 1 Perbaikan Audit Protokol v2 (Migrasi 172-174)
--
-- Aman dijalankan di Supabase SQL Editor atau `psql` sesudah migrasi 172, 173,
-- dan 174 diterapkan (direlokasi dari 166-168 agar berada sesudah 170-171 live).
-- Seluruh mutasi uji dibungkus BEGIN ... ROLLBACK sehingga tidak meninggalkan data kotor.
--
-- Skenario yang diuji:
-- 01_publish_and_claim_otk_pool      : F-1 publish & claim mengembalikan key_id + signature
-- 02_f4_stranger_claim_blocked       : F-4 pihak asing ditolak 42501
-- 03_f4_pending_chat_request_denied  : F-4 pengirim undangan pending ditolak 42501
-- 04_f4_blocked_user_denied          : F-4 user terblokir ditolak 42501 walau ada kontak/request
-- 05_blindspot1_epoch_bump_serial_reset : BS#1 epoch naik mengizinkan serial=1; rollback ditolak
-- 06_blindspot2_old_device_otk_purged   : BS#2 ganti device menghapus OTK tak terpakai dev lama
-- 07_f13_and_blindspot3_upgrade_gate    : F-13 + BS#3 upgrade ditolak bila ada peserta non-v2 / downgrade v1
-- 08_120_claims_pool_exhaustion_and_fallback : 2A 100 OTK habis -> 20 klaim jatuh ke last-resort fallback key (120 caller berbeda)
-- 09_fallback_enforces_pair_rate_limit_10_per_10m : 1 caller sama pada pool kosong tetap dibatasi 10/10m (ke-11 ditolak 42501)
-- 10_interleaving_upgrade_vs_apk_downgrade_and_epoch_switch : race ganti device / downgrade APK v1 sebelum upgrade ditolak 42501
-- 11_interleaving_last_otk_consumed_next_sender_gets_fallback_no_dup : 2 pengirim saat sisa OTK=1 tidak pernah duplikasi OTK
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
  v_rl_caller UUID := gen_random_uuid();
  v_peer_race UUID := gen_random_uuid();
  v_race_room UUID := gen_random_uuid();
  v_target_rc UUID := gen_random_uuid();
  v_s1        UUID := gen_random_uuid();
  v_s2        UUID := gen_random_uuid();
  v_room_id   UUID := gen_random_uuid();
  v_res            JSONB;
  v_res2           JSONB;
  v_sqlstate       TEXT;
  v_first_sqlstate TEXT;
  v_race_st1       TEXT;
  v_race_st2       TEXT;
  v_race_ver       INT;
  v_count          INT;
  v_otks_100       JSONB := '[]'::jsonb;
  v_regular_120    INT := 0;
  v_fallback_120   INT := 0;
  v_rl_ok          INT := 0;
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

  UPDATE public.profiles
  SET chat_invitation_mode = 'approved_only'
  WHERE id = v_bob;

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

  -- ── 01: Alice & Bob kontak bilateral -> publish & claim mengembalikan key_id + signature
  INSERT INTO public.user_contacts (user_id, contact_user_id)
  VALUES (v_alice, v_bob), (v_bob, v_alice);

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

  -- ── 03: Pengirim chat_requests pending ditolak 42501 oleh F-4 (migrasi 188) ─
  INSERT INTO public.chat_requests (sender_id, receiver_id, invitation_note, status)
  VALUES (v_stranger, v_bob, 'probe wave1', 'pending');

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_bob);
    INSERT INTO _probe_results VALUES ('03_f4_pending_chat_request_denied', 'FAIL', 'should have raised 42501');
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
    INSERT INTO _probe_results VALUES (
      '03_f4_pending_chat_request_denied',
      CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
      'sqlstate=' || v_sqlstate
    );
  END;

  -- ── 04: User terblokir ditolak 42501 meski memiliki kontak bilateral/request ─
  INSERT INTO public.user_contacts (user_id, contact_user_id)
  VALUES (v_blocked, v_bob), (v_bob, v_blocked);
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

  -- ── 08: 2A 120 klaim (100 OTK habis -> 20 klaim jatuh ke last-resort fallback).
  -- Catatan eksplisit: skenario ini memakai 120 caller_id BERBEDA untuk
  -- mensimulasikan banjir sesi masuk dari banyak pengirim saat target offline,
  -- karena rate limit (10/10m) berlaku PER PASANGAN (caller_id, target_id) —
  -- termasuk ketika klaim jatuh ke fallback (diverifikasi di skenario 09).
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
    VALUES (v_caller120, v_target120), (v_target120, v_caller120);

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

  -- ── 09: Klaim fallback tetap tunduk pada rate limit 10/10m per pasangan ────
  INSERT INTO auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at
  ) VALUES (
    v_rl_caller, 'authenticated', 'authenticated', 'w1_rl_' || v_rl_caller::TEXT || '@example.test', '', NOW(), NOW(), NOW()
  ) ON CONFLICT (id) DO NOTHING;
  INSERT INTO public.profiles (id, username, email, pin_hash)
  VALUES (
    v_rl_caller, 'w1_rl_' || left(v_rl_caller::TEXT, 8), 'w1_rl_' || v_rl_caller::TEXT || '@example.test', repeat('0', 64)
  ) ON CONFLICT (id) DO NOTHING;
  INSERT INTO public.user_contacts (user_id, contact_user_id)
  VALUES (v_rl_caller, v_target120), (v_target120, v_rl_caller);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_rl_caller, 'role', 'authenticated')::TEXT, true);
  FOR v_i IN 1..10 LOOP
    v_res := public.claim_v2_prekey_bundle(v_target120);
    IF COALESCE((v_res->>'used_fallback')::BOOLEAN, FALSE) = TRUE THEN
      v_rl_ok := v_rl_ok + 1;
    END IF;
  END LOOP;
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_target120);
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;
  INSERT INTO _probe_results VALUES (
    '09_fallback_enforces_pair_rate_limit_10_per_10m',
    CASE WHEN v_rl_ok = 10 AND v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
    'fallback_ok=' || v_rl_ok || ' claim_11_sqlstate=' || v_sqlstate
  );

  -- ── 10: Interleaving upgrade room vs ganti perangkat & downgrade APK v1 ────
  INSERT INTO auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at
  ) VALUES (
    v_peer_race, 'authenticated', 'authenticated', 'w1_pr_' || v_peer_race::TEXT || '@example.test', '', NOW(), NOW(), NOW()
  ) ON CONFLICT (id) DO NOTHING;
  INSERT INTO public.profiles (id, username, email, pin_hash)
  VALUES (
    v_peer_race, 'w1_pr_' || left(v_peer_race::TEXT, 8), 'w1_pr_' || v_peer_race::TEXT || '@example.test', repeat('0', 64)
  ) ON CONFLICT (id) DO NOTHING;
  INSERT INTO public.chat_rooms (id, room_type, encryption_version)
  VALUES (v_race_room, 'normal', 0);
  INSERT INTO public.room_participants (room_id, profile_id, role) VALUES
    (v_race_room, v_alice,     'member'),
    (v_race_room, v_peer_race, 'member');

  -- Awalnya v_peer_race punya bundle v2 aktif di dev-r1 epoch 1.
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_peer_race, 'role', 'authenticated')::TEXT, true);
  PERFORM public.register_device_v2('dev-r1', NULL, 'Race Phone 1', 'android', '2.16.6');
  PERFORM public.publish_v2_prekey_bundle(
    'dev-r1', 1, 1,
    v_dummy_pk, v_dummy_pk, v_dummy_pq, v_dummy_sg, '[]'::jsonb, '[]'::jsonb, NULL
  );

  -- Interleaving A: sebelum Alice memanggil upgrade, lawan login di dev-r2 (epoch 2 tanpa bundle v2).
  PERFORM public.register_device_v2('dev-r2', NULL, 'Race Phone 2', 'android', '2.16.6');
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_alice, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.upgrade_room_encryption_v2(v_race_room);
    v_race_st1 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_race_st1 = RETURNED_SQLSTATE;
  END;

  -- Interleaving B: lawan sempat publish v2 di dev-r2 epoch 2, lalu downgrade ke APK v1 tepat sebelum upgrade.
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_peer_race, 'role', 'authenticated')::TEXT, true);
  PERFORM public.publish_v2_prekey_bundle(
    'dev-r2', 2, 1,
    v_dummy_pk, v_dummy_pk, v_dummy_pq, v_dummy_sg, '[]'::jsonb, '[]'::jsonb, NULL
  );
  PERFORM public.register_device('dev-r2', NULL, 'Race Phone 2', 'android', '2.16.6');
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_alice, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.upgrade_room_encryption_v2(v_race_room);
    v_race_st2 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_race_st2 = RETURNED_SQLSTATE;
  END;

  SELECT encryption_version INTO v_race_ver FROM public.chat_rooms WHERE id = v_race_room;
  INSERT INTO _probe_results VALUES (
    '10_interleaving_upgrade_vs_apk_downgrade_and_epoch_switch',
    CASE WHEN v_race_st1 = '42501' AND v_race_st2 = '42501' AND v_race_ver = 0 THEN 'PASS' ELSE 'FAIL' END,
    'epoch_switch=' || v_race_st1 || ' apk_downgrade=' || v_race_st2 || ' room_ver=' || v_race_ver
  );

  -- ── 11: Interleaving sisa OTK = 1: pengirim 1 dapat OTK, pengirim 2 dapat fallback
  INSERT INTO auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at
  ) VALUES
    (v_target_rc, 'authenticated', 'authenticated', 'w1_tr_' || v_target_rc::TEXT || '@example.test', '', NOW(), NOW(), NOW()),
    (v_s1,        'authenticated', 'authenticated', 'w1_s1_' || v_s1::TEXT        || '@example.test', '', NOW(), NOW(), NOW()),
    (v_s2,        'authenticated', 'authenticated', 'w1_s2_' || v_s2::TEXT        || '@example.test', '', NOW(), NOW(), NOW())
  ON CONFLICT (id) DO NOTHING;
  INSERT INTO public.profiles (id, username, email, pin_hash) VALUES
    (v_target_rc, 'w1_tr_' || left(v_target_rc::TEXT, 8), 'w1_tr_' || v_target_rc::TEXT || '@example.test', repeat('0', 64)),
    (v_s1,        'w1_s1_' || left(v_s1::TEXT, 8),        'w1_s1_' || v_s1::TEXT        || '@example.test', repeat('0', 64)),
    (v_s2,        'w1_s2_' || left(v_s2::TEXT, 8),        'w1_s2_' || v_s2::TEXT        || '@example.test', repeat('0', 64))
  ON CONFLICT (id) DO NOTHING;
  INSERT INTO public.user_contacts (user_id, contact_user_id) VALUES
    (v_s1, v_target_rc),
    (v_target_rc, v_s1),
    (v_s2, v_target_rc),
    (v_target_rc, v_s2);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_target_rc, 'role', 'authenticated')::TEXT, true);
  PERFORM public.register_device_v2('dev-rc', NULL, 'Race Target', 'android', '2.16.6');
  PERFORM public.publish_v2_prekey_bundle(
    'dev-rc', 1, 1,
    v_dummy_pk, v_dummy_pk, v_dummy_pq, v_dummy_sg,
    jsonb_build_array(
      jsonb_build_object('key_id', 'otk-only-1', 'public_key', v_dummy_pk, 'signature', v_dummy_sg)
    ),
    '[]'::jsonb,
    jsonb_build_object('key_id', 'fb:race-1', 'public_key', v_dummy_pk, 'signature', v_dummy_sg)
  );

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_s1, 'role', 'authenticated')::TEXT, true);
  v_res := public.claim_v2_prekey_bundle(v_target_rc);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_s2, 'role', 'authenticated')::TEXT, true);
  v_res2 := public.claim_v2_prekey_bundle(v_target_rc);

  INSERT INTO _probe_results VALUES (
    '11_interleaving_last_otk_consumed_next_sender_gets_fallback_no_dup',
    CASE
      WHEN (v_res->'olm_otk'->>'key_id') = 'otk-only-1'
       AND COALESCE((v_res->>'used_fallback')::BOOLEAN, TRUE) = FALSE
       AND (v_res2->'olm_otk'->>'key_id') = 'fb:race-1'
       AND COALESCE((v_res2->>'used_fallback')::BOOLEAN, FALSE) = TRUE
      THEN 'PASS' ELSE 'FAIL'
    END,
    's1=' || COALESCE(v_res->'olm_otk'->>'key_id', 'null') || ' s2=' || COALESCE(v_res2->'olm_otk'->>'key_id', 'null')
  );
END $$;

SELECT scenario, status, detail
FROM _probe_results
ORDER BY scenario;

ROLLBACK;

-- ==============================================================================
-- Uji Konkurensi 2-Koneksi Paralel (`FOR UPDATE SKIP LOCKED`, jalankan di 2 tab psql/SQL Editor):
--   Tab 1 (tahan lock pada OTK terakhir tanpa commit):
--     BEGIN;
--     SELECT id FROM public.v2_one_time_prekeys
--      WHERE profile_id = '<TARGET_UUID>' AND key_kind = 'olm_otk' AND consumed_at IS NULL
--      ORDER BY created_at ASC LIMIT 1 FOR UPDATE;
--   Tab 2 (langsung klaim saat Tab 1 masih terbuka):
--     BEGIN;
--     SELECT set_config('request.jwt.claims', json_build_object('sub','<CALLER2_UUID>','role','authenticated')::TEXT, true);
--     SELECT public.claim_v2_prekey_bundle('<TARGET_UUID>'); -- wajib langsung kembali dg used_fallback=true tanpa menunggu Tab 1
--     ROLLBACK;
--   Tab 1:
--     ROLLBACK;
-- ==============================================================================
