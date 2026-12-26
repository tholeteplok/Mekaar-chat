-- ==============================================================================
-- Probe SQL Live: Migrasi 188 (F-4 Relasi Sepihak, RLS chat_requests, Direct Room)
--
-- Aman dijalankan di Supabase SQL Editor atau `psql` sesudah migrasi 188,
-- migrasi 189, dan migrasi 190 diterapkan. Seluruh mutasi uji dibungkus BEGIN ... ROLLBACK
-- sehingga tidak meninggalkan data kotor.
--
-- Skenario:
-- 01_tanpa_relasi_ditolak
-- 02_kontak_satu_arah_ditolak
-- 03_pending_pengirim_ditolak
-- 04_insert_langsung_accepted_ditolak
-- 05_update_status_oleh_pengirim_ditolak
-- 06_terima_rpc_lalu_claim_tepat_satu_otk
-- 07_ruang_langsung_tanpa_dasar_ditolak_tanpa_sisa_baris
-- 08_target_everyone_berhasil
-- 09_sesama_anggota_grup_aktif_berhasil
-- 10_undangan_grup_pending_tidak_memberi_claim
-- 11_terblokir_tetap_ditolak
-- 12_helper_pasangan_arbitrer_ditolak
-- 13_dua_pending_pasangan_sama_ditolak_constraint
-- 14_interleaving_claim_bersamaan_terima_dan_blokir
-- 15_overload_2_argumen_ditolak_authenticated
-- 16_sesama_anggota_grup_aktif_direct_room_berhasil
-- 17_undangan_grup_pending_direct_room_ditolak
-- 18_anggota_grup_keluar_direct_room_ditolak
-- 19_delete_chat_requests_matrix_tiga_aktor
-- ==============================================================================

BEGIN;

CREATE TEMP TABLE _probe_188_results (
  scenario TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  detail TEXT NOT NULL
) ON COMMIT DROP;

DO $$
DECLARE
  v_alice         UUID := gen_random_uuid();
  v_bob           UUID := gen_random_uuid();
  v_stranger      UUID := gen_random_uuid();
  v_everyone      UUID := gen_random_uuid();
  v_group_peer    UUID := gen_random_uuid();
  v_inv_peer      UUID := gen_random_uuid();
  v_blocked       UUID := gen_random_uuid();
  v_oneway_ab     UUID := gen_random_uuid();
  v_oneway_ba     UUID := gen_random_uuid();
  v_race_peer     UUID := gen_random_uuid();
  v_ex_group_peer UUID := gen_random_uuid();
  v_kick_peer     UUID := gen_random_uuid();
  v_group_room    UUID := gen_random_uuid();
  v_old_dm        UUID := gen_random_uuid();
  v_old_grp_dm    UUID := gen_random_uuid();
  v_req_id        UUID := gen_random_uuid();
  v_dup_req_id    UUID := gen_random_uuid();
  v_race_req_id   UUID := gen_random_uuid();
  v_del_pend_id   UUID := gen_random_uuid();
  v_room_id       UUID;
  v_res           JSONB;
  v_sqlstate      TEXT;
  v_st2           TEXT;
  v_st3           TEXT;
  v_st4           TEXT;
  v_st5           TEXT;
  v_st6           TEXT;
  v_status        TEXT;
  v_rows          INT;
  v_rows_r        INT;
  v_rows_t        INT;
  v_rows_s        INT;
  v_rows_acc_s    INT;
  v_rows_acc_r    INT;
  v_rows_acc_t    INT;
  v_cnt_pend      INT;
  v_cnt_acc       INT;
  v_otk_before    INT;
  v_otk_after     INT;
  v_otk_b1        INT;
  v_otk_a1        INT;
  v_uc_before     INT;
  v_uc_after      INT;
  v_rp_before     INT;
  v_rp_after      INT;
  v_ok_rev        BOOLEAN;
  v_ok_arb1       BOOLEAN;
  v_ok_arb2       BOOLEAN;
  v_ok_rel1       BOOLEAN;
  v_ok_rel2       BOOLEAN;
  v_ok_rel3       BOOLEAN;
  v_priv_pub              BOOLEAN;
  v_priv_anon             BOOLEAN;
  v_overload_2arg_dropped BOOLEAN;
  v_priv_3arg             BOOLEAN;
  v_dummy_pk      TEXT := encode(convert_to(repeat('A', 32), 'UTF8'), 'base64');
  v_dummy_pq      TEXT := encode(convert_to(repeat('B', 64), 'UTF8'), 'base64');
  v_dummy_sg      TEXT := encode(convert_to(repeat('C', 64), 'UTF8'), 'base64');
BEGIN
  -- ── Seed pengguna uji (aman terhadap trigger on_auth_user_created) ─────────
  INSERT INTO auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at
  ) VALUES
    (v_alice,         'authenticated', 'authenticated', 'f4_a_'  || v_alice::TEXT         || '@example.test', '', NOW(), NOW(), NOW()),
    (v_bob,           'authenticated', 'authenticated', 'f4_b_'  || v_bob::TEXT           || '@example.test', '', NOW(), NOW(), NOW()),
    (v_stranger,      'authenticated', 'authenticated', 'f4_s_'  || v_stranger::TEXT      || '@example.test', '', NOW(), NOW(), NOW()),
    (v_everyone,      'authenticated', 'authenticated', 'f4_e_'  || v_everyone::TEXT      || '@example.test', '', NOW(), NOW(), NOW()),
    (v_group_peer,    'authenticated', 'authenticated', 'f4_gp_' || v_group_peer::TEXT    || '@example.test', '', NOW(), NOW(), NOW()),
    (v_inv_peer,      'authenticated', 'authenticated', 'f4_ip_' || v_inv_peer::TEXT      || '@example.test', '', NOW(), NOW(), NOW()),
    (v_blocked,       'authenticated', 'authenticated', 'f4_x_'  || v_blocked::TEXT       || '@example.test', '', NOW(), NOW(), NOW()),
    (v_oneway_ab,     'authenticated', 'authenticated', 'f4_oa_' || v_oneway_ab::TEXT     || '@example.test', '', NOW(), NOW(), NOW()),
    (v_oneway_ba,     'authenticated', 'authenticated', 'f4_ob_' || v_oneway_ba::TEXT     || '@example.test', '', NOW(), NOW(), NOW()),
    (v_race_peer,     'authenticated', 'authenticated', 'f4_rc_' || v_race_peer::TEXT     || '@example.test', '', NOW(), NOW(), NOW()),
    (v_ex_group_peer, 'authenticated', 'authenticated', 'f4_eg_' || v_ex_group_peer::TEXT || '@example.test', '', NOW(), NOW(), NOW()),
    (v_kick_peer,     'authenticated', 'authenticated', 'f4_kp_' || v_kick_peer::TEXT     || '@example.test', '', NOW(), NOW(), NOW())
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.profiles (id, username, email, pin_hash) VALUES
    (v_alice,         'f4_a_'  || left(v_alice::TEXT, 8),         'f4_a_'  || v_alice::TEXT         || '@example.test', repeat('0', 64)),
    (v_bob,           'f4_b_'  || left(v_bob::TEXT, 8),           'f4_b_'  || v_bob::TEXT           || '@example.test', repeat('0', 64)),
    (v_stranger,      'f4_s_'  || left(v_stranger::TEXT, 8),      'f4_s_'  || v_stranger::TEXT      || '@example.test', repeat('0', 64)),
    (v_everyone,      'f4_e_'  || left(v_everyone::TEXT, 8),      'f4_e_'  || v_everyone::TEXT      || '@example.test', repeat('0', 64)),
    (v_group_peer,    'f4_gp_' || left(v_group_peer::TEXT, 8),    'f4_gp_' || v_group_peer::TEXT    || '@example.test', repeat('0', 64)),
    (v_inv_peer,      'f4_ip_' || left(v_inv_peer::TEXT, 8),      'f4_ip_' || v_inv_peer::TEXT      || '@example.test', repeat('0', 64)),
    (v_blocked,       'f4_x_'  || left(v_blocked::TEXT, 8),       'f4_x_'  || v_blocked::TEXT       || '@example.test', repeat('0', 64)),
    (v_oneway_ab,     'f4_oa_' || left(v_oneway_ab::TEXT, 8),     'f4_oa_' || v_oneway_ab::TEXT     || '@example.test', repeat('0', 64)),
    (v_oneway_ba,     'f4_ob_' || left(v_oneway_ba::TEXT, 8),     'f4_ob_' || v_oneway_ba::TEXT     || '@example.test', repeat('0', 64)),
    (v_race_peer,     'f4_rc_' || left(v_race_peer::TEXT, 8),     'f4_rc_' || v_race_peer::TEXT     || '@example.test', repeat('0', 64)),
    (v_ex_group_peer, 'f4_eg_' || left(v_ex_group_peer::TEXT, 8), 'f4_eg_' || v_ex_group_peer::TEXT || '@example.test', repeat('0', 64)),
    (v_kick_peer,     'f4_kp_' || left(v_kick_peer::TEXT, 8),     'f4_kp_' || v_kick_peer::TEXT     || '@example.test', repeat('0', 64))
  ON CONFLICT (id) DO NOTHING;

  UPDATE public.profiles
  SET chat_invitation_mode = 'approved_only'
  WHERE id IN (
    v_alice, v_bob, v_stranger, v_group_peer, v_inv_peer, v_blocked,
    v_oneway_ab, v_oneway_ba, v_race_peer, v_ex_group_peer, v_kick_peer
  );

  UPDATE public.profiles
  SET chat_invitation_mode = 'everyone'
  WHERE id = v_everyone;

  -- Bob publish bundle + 5 OTK
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_bob, 'role', 'authenticated')::TEXT, true);
  PERFORM public.register_device_v2('dev-188-bob', NULL, 'Bob 188', 'android', '2.16.6');
  PERFORM public.publish_v2_prekey_bundle(
    'dev-188-bob', 1, 1,
    v_dummy_pk, v_dummy_pk, v_dummy_pq, v_dummy_sg,
    jsonb_build_array(
      jsonb_build_object('key_id', 'otk-1', 'public_key', v_dummy_pk, 'signature', v_dummy_sg),
      jsonb_build_object('key_id', 'otk-2', 'public_key', v_dummy_pk, 'signature', v_dummy_sg),
      jsonb_build_object('key_id', 'otk-3', 'public_key', v_dummy_pk, 'signature', v_dummy_sg),
      jsonb_build_object('key_id', 'otk-4', 'public_key', v_dummy_pk, 'signature', v_dummy_sg),
      jsonb_build_object('key_id', 'otk-5', 'public_key', v_dummy_pk, 'signature', v_dummy_sg)
    ),
    '[]'::jsonb,
    jsonb_build_object('key_id', 'fb:bob-188', 'public_key', v_dummy_pk, 'signature', v_dummy_sg)
  );

  -- Target mode 'everyone' publish bundle + 2 OTK
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_everyone, 'role', 'authenticated')::TEXT, true);
  PERFORM public.register_device_v2('dev-188-ev', NULL, 'Everyone 188', 'android', '2.16.6');
  PERFORM public.publish_v2_prekey_bundle(
    'dev-188-ev', 1, 1,
    v_dummy_pk, v_dummy_pk, v_dummy_pq, v_dummy_sg,
    jsonb_build_array(
      jsonb_build_object('key_id', 'otk-e1', 'public_key', v_dummy_pk, 'signature', v_dummy_sg),
      jsonb_build_object('key_id', 'otk-e2', 'public_key', v_dummy_pk, 'signature', v_dummy_sg)
    ),
    '[]'::jsonb,
    NULL
  );

  -- ── 01: Tanpa relasi ditolak 42501, 0 OTK terkonsumsi ───────────────────────
  SELECT COUNT(*)::INT INTO v_otk_before
  FROM public.v2_one_time_prekeys
  WHERE profile_id = v_bob AND consumed_at IS NULL;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_bob);
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;

  SELECT COUNT(*)::INT INTO v_otk_after
  FROM public.v2_one_time_prekeys
  WHERE profile_id = v_bob AND consumed_at IS NULL;

  INSERT INTO _probe_188_results VALUES (
    '01_tanpa_relasi_ditolak',
    CASE WHEN v_sqlstate = '42501' AND v_otk_before = v_otk_after THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s otk_delta=%s', v_sqlstate, v_otk_before - v_otk_after)
  );

  -- ── 02: Kontak satu arah ditolak (kedua variasi arah) ───────────────────────
  INSERT INTO public.user_contacts (user_id, contact_user_id) VALUES
    (v_oneway_ab, v_bob),
    (v_bob, v_oneway_ba);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_oneway_ab, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_bob);
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_oneway_ba, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_bob);
    v_st2 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_st2 = RETURNED_SQLSTATE;
  END;

  INSERT INTO _probe_188_results VALUES (
    '02_kontak_satu_arah_ditolak',
    CASE WHEN v_sqlstate = '42501' AND v_st2 = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('caller_to_target=%s target_to_caller=%s', v_sqlstate, v_st2)
  );

  -- ── 03: Pending pengirim ditolak (arah balik target->pemanggil tetap lolos) ─
  INSERT INTO public.chat_requests (id, sender_id, receiver_id, invitation_note, status)
  VALUES (v_req_id, v_alice, v_bob, 'Halo Bob, uji F-4 migrasi 188.', 'pending');

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_alice, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_bob);
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_bob, 'role', 'authenticated')::TEXT, true);
  v_ok_rev := public.can_access_v2_peer_bundle(v_bob, v_alice);

  INSERT INTO _probe_188_results VALUES (
    '03_pending_pengirim_ditolak',
    CASE WHEN v_sqlstate = '42501' AND v_ok_rev THEN 'PASS' ELSE 'FAIL' END,
    format('sender_sqlstate=%s receiver_can_access=%s', v_sqlstate, v_ok_rev)
  );

  -- ── 04: Insert langsung accepted & self-insert ditolak RLS ──────────────────
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::TEXT, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    INSERT INTO public.chat_requests (sender_id, receiver_id, invitation_note, status)
    VALUES (v_stranger, v_bob, 'Bypass langsung accepted', 'accepted');
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::TEXT, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    INSERT INTO public.chat_requests (sender_id, receiver_id, invitation_note, status)
    VALUES (v_stranger, v_stranger, 'Self insert', 'pending');
    v_st2 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_st2 = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  INSERT INTO _probe_188_results VALUES (
    '04_insert_langsung_accepted_ditolak',
    CASE WHEN v_sqlstate = '42501' AND v_st2 = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('accepted_sqlstate=%s self_sqlstate=%s', v_sqlstate, v_st2)
  );

  -- ── 05: Update status oleh pengirim ditolak RLS (ROW_COUNT=0 atau 42501) ────
  v_rows := -1;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_alice, 'role', 'authenticated')::TEXT, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    UPDATE public.chat_requests
    SET status = 'accepted', updated_at = NOW()
    WHERE id = v_req_id;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  SELECT status INTO v_status FROM public.chat_requests WHERE id = v_req_id;

  INSERT INTO _probe_188_results VALUES (
    '05_update_status_oleh_pengirim_ditolak',
    CASE WHEN ((v_sqlstate = 'NO_ERROR' AND v_rows = 0) OR v_sqlstate = '42501') AND v_status = 'pending'
      THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s rows=%s status=%s', v_sqlstate, v_rows, COALESCE(v_status, 'null'))
  );

  -- ── 06: Terima lewat RPC lalu claim berhasil tepat satu OTK ─────────────────
  SELECT COUNT(*)::INT INTO v_otk_before
  FROM public.v2_one_time_prekeys
  WHERE profile_id = v_bob AND consumed_at IS NULL;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_bob, 'role', 'authenticated')::TEXT, true);
  PERFORM public.accept_chat_request_bilateral(v_req_id);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_alice, 'role', 'authenticated')::TEXT, true);
  v_res := public.claim_v2_prekey_bundle(v_bob);

  SELECT COUNT(*)::INT INTO v_otk_after
  FROM public.v2_one_time_prekeys
  WHERE profile_id = v_bob AND consumed_at IS NULL;

  INSERT INTO _probe_188_results VALUES (
    '06_terima_rpc_lalu_claim_tepat_satu_otk',
    CASE WHEN COALESCE((v_res->>'used_fallback')::BOOLEAN, TRUE) = FALSE
          AND (v_res->'olm_otk'->>'key_id') IS NOT NULL
          AND (v_otk_before - v_otk_after) = 1
      THEN 'PASS' ELSE 'FAIL' END,
    format('key_id=%s otk_delta=%s', COALESCE(v_res->'olm_otk'->>'key_id', 'null'), v_otk_before - v_otk_after)
  );

  -- ── 07: Ruang langsung tanpa dasar ditolak tanpa sisa baris; room lama tetap bisa dibuka
  SELECT COUNT(*)::INT INTO v_uc_before
  FROM public.user_contacts
  WHERE (user_id = v_stranger AND contact_user_id = v_bob)
     OR (user_id = v_bob AND contact_user_id = v_stranger);
  SELECT COUNT(*)::INT INTO v_rp_before
  FROM public.room_participants rp1
  JOIN public.room_participants rp2 ON rp2.room_id = rp1.room_id
  WHERE rp1.profile_id = v_stranger AND rp2.profile_id = v_bob;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.get_or_create_direct_room(v_bob, 'normal', TRUE);
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_oneway_ab, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.get_or_create_direct_room(v_bob, 'normal', TRUE);
    v_st2 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_st2 = RETURNED_SQLSTATE;
  END;

  SELECT COUNT(*)::INT INTO v_uc_after
  FROM public.user_contacts
  WHERE (user_id = v_stranger AND contact_user_id = v_bob)
     OR (user_id = v_bob AND contact_user_id = v_stranger);
  SELECT COUNT(*)::INT INTO v_rp_after
  FROM public.room_participants rp1
  JOIN public.room_participants rp2 ON rp2.room_id = rp1.room_id
  WHERE rp1.profile_id = v_stranger AND rp2.profile_id = v_bob;

  -- Room lama (peserta sudah ada, deleted_at terisi) tetap dapat dibuka
  INSERT INTO public.chat_rooms (id, room_type) VALUES (v_old_dm, 'normal');
  INSERT INTO public.room_participants (room_id, profile_id, deleted_at) VALUES
    (v_old_dm, v_stranger, NOW() - INTERVAL '1 hour'),
    (v_old_dm, v_oneway_ba, NULL);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::TEXT, true);
  v_room_id := public.get_or_create_direct_room(v_oneway_ba, 'normal', TRUE);

  INSERT INTO _probe_188_results VALUES (
    '07_ruang_langsung_tanpa_dasar_ditolak_tanpa_sisa_baris',
    CASE WHEN v_sqlstate = '42501'
          AND v_st2 = '42501'
          AND v_uc_after = v_uc_before
          AND v_rp_after = v_rp_before
          AND v_room_id = v_old_dm
      THEN 'PASS' ELSE 'FAIL' END,
    format('stranger=%s oneway=%s uc_delta=%s rp_delta=%s old_room_ok=%s',
      v_sqlstate, v_st2, v_uc_after - v_uc_before, v_rp_after - v_rp_before, (v_room_id = v_old_dm))
  );

  -- ── 08: Target mode 'everyone' berhasil ─────────────────────────────────────
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::TEXT, true);
  v_res := public.claim_v2_prekey_bundle(v_everyone);
  v_room_id := public.get_or_create_direct_room(v_everyone, 'normal', TRUE);

  INSERT INTO _probe_188_results VALUES (
    '08_target_everyone_berhasil',
    CASE WHEN (v_res->'olm_otk'->>'key_id') IS NOT NULL AND v_room_id IS NOT NULL
      THEN 'PASS' ELSE 'FAIL' END,
    format('key_id=%s room=%s', COALESCE(v_res->'olm_otk'->>'key_id', 'null'), COALESCE(v_room_id::TEXT, 'null'))
  );

  -- ── 09: Sesama anggota grup aktif berhasil ──────────────────────────────────
  INSERT INTO public.chat_rooms (id, room_type, name, created_by)
  VALUES (v_group_room, 'group', 'Probe Group 188', v_bob);
  INSERT INTO public.room_participants (room_id, profile_id, role, deleted_at) VALUES
    (v_group_room, v_bob, 'owner', NULL),
    (v_group_room, v_group_peer, 'member', NULL);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_group_peer, 'role', 'authenticated')::TEXT, true);
  v_res := public.claim_v2_prekey_bundle(v_bob);

  INSERT INTO _probe_188_results VALUES (
    '09_sesama_anggota_grup_aktif_berhasil',
    CASE WHEN (v_res->'olm_otk'->>'key_id') IS NOT NULL THEN 'PASS' ELSE 'FAIL' END,
    format('key_id=%s', COALESCE(v_res->'olm_otk'->>'key_id', 'null'))
  );

  -- ── 10: Undangan grup pending tidak memberi claim ───────────────────────────
  INSERT INTO public.group_invitations (room_id, inviter_id, invitee_id, status, expires_at)
  VALUES (v_group_room, v_bob, v_inv_peer, 'pending', NOW() + INTERVAL '7 days');

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_inv_peer, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_bob);
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_bob, 'role', 'authenticated')::TEXT, true);
  v_ok_rev := public.can_access_v2_peer_bundle(v_bob, v_inv_peer);

  INSERT INTO _probe_188_results VALUES (
    '10_undangan_grup_pending_tidak_memberi_claim',
    CASE WHEN v_sqlstate = '42501' AND NOT v_ok_rev THEN 'PASS' ELSE 'FAIL' END,
    format('invitee_sqlstate=%s inviter_can_access=%s', v_sqlstate, v_ok_rev)
  );

  -- ── 11: Terblokir tetap ditolak (meski kontak bilateral / target everyone) ──
  INSERT INTO public.user_contacts (user_id, contact_user_id) VALUES
    (v_blocked, v_bob),
    (v_bob, v_blocked);
  INSERT INTO public.user_blocks (blocker_id, blocked_id) VALUES
    (v_bob, v_blocked),
    (v_everyone, v_blocked);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_blocked, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_bob);
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_everyone);
    v_st2 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_st2 = RETURNED_SQLSTATE;
  END;
  BEGIN
    PERFORM public.get_or_create_direct_room(v_bob, 'normal', TRUE);
    v_st3 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_st3 = RETURNED_SQLSTATE;
  END;

  INSERT INTO _probe_188_results VALUES (
    '11_terblokir_tetap_ditolak',
    CASE WHEN v_sqlstate = '42501' AND v_st2 = '42501' AND v_st3 = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('claim_bob=%s claim_everyone=%s room_bob=%s', v_sqlstate, v_st2, v_st3)
  );

  -- ── 12: Helper pasangan arbitrer ditolak ────────────────────────────────────
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::TEXT, true);
  v_ok_arb1 := public.can_access_v2_peer_bundle(v_alice, v_bob);
  v_ok_arb2 := public.can_access_v2_peer_bundle(v_bob, v_bob);

  INSERT INTO _probe_188_results VALUES (
    '12_helper_pasangan_arbitrer_ditolak',
    CASE WHEN NOT v_ok_arb1 AND NOT v_ok_arb2 THEN 'PASS' ELSE 'FAIL' END,
    format('other_pair=%s other_self=%s', v_ok_arb1, v_ok_arb2)
  );

  -- ── 13: Dua pending pasangan sama satu ditolak constraint 23505 ─────────────
  INSERT INTO public.chat_requests (id, sender_id, receiver_id, invitation_note, status)
  VALUES (v_dup_req_id, v_stranger, v_inv_peer, 'Pending pertama pasangan sama.', 'pending');

  BEGIN
    INSERT INTO public.chat_requests (sender_id, receiver_id, invitation_note, status)
    VALUES (v_stranger, v_inv_peer, 'Pending kedua duplikat.', 'pending');
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;

  UPDATE public.chat_requests SET status = 'rejected' WHERE id = v_dup_req_id;
  BEGIN
    INSERT INTO public.chat_requests (sender_id, receiver_id, invitation_note, status)
    VALUES (v_stranger, v_inv_peer, 'Pending baru sesudah rejected.', 'pending');
    v_st2 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_st2 = RETURNED_SQLSTATE;
  END;

  INSERT INTO _probe_188_results VALUES (
    '13_dua_pending_pasangan_sama_ditolak_constraint',
    CASE WHEN v_sqlstate = '23505' AND v_st2 = 'NO_ERROR' THEN 'PASS' ELSE 'FAIL' END,
    format('dup_sqlstate=%s after_reject=%s', v_sqlstate, v_st2)
  );

  -- ── 14: Interleaving claim vs terima dan blokir + cek has_accepted_chat_relation
  INSERT INTO public.chat_requests (id, sender_id, receiver_id, invitation_note, status)
  VALUES (v_race_req_id, v_race_peer, v_bob, 'Uji interleaving claim terima blokir.', 'pending');

  SELECT COUNT(*)::INT INTO v_otk_b1
  FROM public.v2_one_time_prekeys
  WHERE profile_id = v_bob AND consumed_at IS NULL;

  -- (a) sebelum terima: claim gagal 42501 & 0 OTK
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_race_peer, 'role', 'authenticated')::TEXT, true);
  v_ok_rel1 := public.has_accepted_chat_relation(v_bob);
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_bob);
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;

  -- terima oleh Bob -> has_accepted_chat_relation true & claim ambil 1 OTK
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_bob, 'role', 'authenticated')::TEXT, true);
  PERFORM public.accept_chat_request_bilateral(v_race_req_id);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_race_peer, 'role', 'authenticated')::TEXT, true);
  v_ok_rel2 := public.has_accepted_chat_relation(v_bob);
  v_res := public.claim_v2_prekey_bundle(v_bob);

  SELECT COUNT(*)::INT INTO v_otk_a1
  FROM public.v2_one_time_prekeys
  WHERE profile_id = v_bob AND consumed_at IS NULL;

  -- (b) blokir setelah diterima -> claim langsung ditolak 42501
  INSERT INTO public.user_blocks (blocker_id, blocked_id) VALUES (v_bob, v_race_peer);
  BEGIN
    PERFORM public.claim_v2_prekey_bundle(v_bob);
    v_st2 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_st2 = RETURNED_SQLSTATE;
  END;

  -- Cek has_accepted_chat_relation untuk kontak satu arah = FALSE
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_oneway_ab, 'role', 'authenticated')::TEXT, true);
  v_ok_rel3 := public.has_accepted_chat_relation(v_bob);

  INSERT INTO _probe_188_results VALUES (
    '14_interleaving_claim_bersamaan_terima_dan_blokir',
    CASE WHEN v_sqlstate = '42501'
          AND (v_otk_b1 - v_otk_a1) = 1
          AND v_st2 = '42501'
          AND NOT v_ok_rel1
          AND v_ok_rel2
          AND NOT v_ok_rel3
      THEN 'PASS' ELSE 'FAIL' END,
    format('before_accept=%s otk_delta=%s after_block=%s rel=%s/%s/%s',
      v_sqlstate, v_otk_b1 - v_otk_a1, v_st2, v_ok_rel1, v_ok_rel2, v_ok_rel3)
  );

  -- ── 15: Overload 2 argumen dihapus (migrasi 190) & panggilan 2 argumen ditolak 42501 ─
  v_overload_2arg_dropped := (
    to_regprocedure('public.get_or_create_direct_room(uuid, text)') IS NULL
  );
  SELECT NOT EXISTS (
    SELECT 1
    FROM pg_proc p
    CROSS JOIN LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
    WHERE p.oid = 'public.get_or_create_direct_room(uuid, text, boolean)'::regprocedure
      AND a.grantee = 0
      AND a.privilege_type = 'EXECUTE'
  ) INTO v_priv_pub;
  v_priv_anon := NOT has_function_privilege('anon', 'public.get_or_create_direct_room(uuid, text, boolean)', 'EXECUTE');
  v_priv_3arg := has_function_privilege('authenticated', 'public.get_or_create_direct_room(uuid, text, boolean)', 'EXECUTE');

  SELECT COUNT(*)::INT INTO v_uc_before
  FROM public.user_contacts
  WHERE (user_id = v_stranger AND contact_user_id = v_bob)
     OR (user_id = v_bob AND contact_user_id = v_stranger);
  SELECT COUNT(*)::INT INTO v_rp_before
  FROM public.room_participants rp1
  JOIN public.room_participants rp2 ON rp2.room_id = rp1.room_id
  WHERE rp1.profile_id = v_stranger AND rp2.profile_id = v_bob;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::TEXT, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    PERFORM public.get_or_create_direct_room(v_bob, 'normal');
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_uc_after
  FROM public.user_contacts
  WHERE (user_id = v_stranger AND contact_user_id = v_bob)
     OR (user_id = v_bob AND contact_user_id = v_stranger);
  SELECT COUNT(*)::INT INTO v_rp_after
  FROM public.room_participants rp1
  JOIN public.room_participants rp2 ON rp2.room_id = rp1.room_id
  WHERE rp1.profile_id = v_stranger AND rp2.profile_id = v_bob;

  INSERT INTO _probe_188_results VALUES (
    '15_overload_2_argumen_ditolak_authenticated',
    CASE WHEN v_overload_2arg_dropped
          AND v_priv_pub
          AND v_priv_anon
          AND v_priv_3arg
          AND v_sqlstate = '42501'
          AND v_uc_after = v_uc_before
          AND v_rp_after = v_rp_before
      THEN 'PASS' ELSE 'FAIL' END,
    format('dropped_2arg=%s revoked_3arg(pub/anon)=%s/%s grant_3arg=%s sqlstate=%s uc_delta=%s rp_delta=%s',
      v_overload_2arg_dropped, v_priv_pub, v_priv_anon, v_priv_3arg, v_sqlstate,
      v_uc_after - v_uc_before, v_rp_after - v_rp_before)
  );

  -- ── 16: Sesama anggota grup aktif non-kontak target approved_only berhasil (khusus 'normal') ─
  SELECT COUNT(*)::INT INTO v_uc_before
  FROM public.user_contacts
  WHERE (user_id = v_group_peer AND contact_user_id = v_bob)
     OR (user_id = v_bob AND contact_user_id = v_group_peer);

  v_room_id := NULL;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_group_peer, 'role', 'authenticated')::TEXT, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    PERFORM public.get_or_create_direct_room(v_bob, 'guardian', TRUE);
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  BEGIN
    SET LOCAL ROLE authenticated;
    v_room_id := public.get_or_create_direct_room(v_bob, 'normal', TRUE);
    v_st2 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_st2 = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_uc_after
  FROM public.user_contacts
  WHERE (user_id = v_group_peer AND contact_user_id = v_bob)
     OR (user_id = v_bob AND contact_user_id = v_group_peer);

  INSERT INTO _probe_188_results VALUES (
    '16_sesama_anggota_grup_aktif_direct_room_berhasil',
    -- Pasca migrasi 194, jalur sesama anggota grup aktif (SKDM) tidak mendaftarkan user_contacts.
    CASE WHEN v_uc_before = 0
          AND v_sqlstate = '42501'
          AND v_st2 = 'NO_ERROR'
          AND v_room_id IS NOT NULL
          AND v_uc_after = 0
      THEN 'PASS' ELSE 'FAIL' END,
    format('uc_before=%s guardian_sqlstate=%s normal_sqlstate=%s room=%s uc_after=%s',
      v_uc_before, v_sqlstate, v_st2, COALESCE(v_room_id::TEXT, 'null'), v_uc_after)
  );

  -- ── 17: Undangan grup pending tetap ditolak membuat ruang langsung ─────────
  SELECT COUNT(*)::INT INTO v_uc_before
  FROM public.user_contacts
  WHERE (user_id = v_inv_peer AND contact_user_id = v_bob)
     OR (user_id = v_bob AND contact_user_id = v_inv_peer);
  SELECT COUNT(*)::INT INTO v_rp_before
  FROM public.room_participants rp1
  JOIN public.room_participants rp2 ON rp2.room_id = rp1.room_id
  WHERE rp1.profile_id = v_inv_peer AND rp2.profile_id = v_bob;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_inv_peer, 'role', 'authenticated')::TEXT, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    PERFORM public.get_or_create_direct_room(v_bob, 'normal', TRUE);
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_uc_after
  FROM public.user_contacts
  WHERE (user_id = v_inv_peer AND contact_user_id = v_bob)
     OR (user_id = v_bob AND contact_user_id = v_inv_peer);
  SELECT COUNT(*)::INT INTO v_rp_after
  FROM public.room_participants rp1
  JOIN public.room_participants rp2 ON rp2.room_id = rp1.room_id
  WHERE rp1.profile_id = v_inv_peer AND rp2.profile_id = v_bob;

  INSERT INTO _probe_188_results VALUES (
    '17_undangan_grup_pending_direct_room_ditolak',
    CASE WHEN v_sqlstate = '42501'
          AND v_uc_after = v_uc_before
          AND v_rp_after = v_rp_before
      THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s uc_delta=%s rp_delta=%s',
      v_sqlstate, v_uc_after - v_uc_before, v_rp_after - v_rp_before)
  );

  -- ── 18: Anggota grup yang keluar/dikeluarkan (deleted_at terisi) ditolak ───
  INSERT INTO public.room_participants (room_id, profile_id, role, deleted_at) VALUES
    (v_group_room, v_ex_group_peer, 'member', NOW() - INTERVAL '5 minutes'),
    (v_group_room, v_kick_peer, 'member', NULL);

  SELECT COUNT(*)::INT INTO v_uc_before
  FROM public.user_contacts
  WHERE (user_id IN (v_ex_group_peer, v_kick_peer) AND contact_user_id = v_bob)
     OR (user_id = v_bob AND contact_user_id IN (v_ex_group_peer, v_kick_peer));
  SELECT COUNT(*)::INT INTO v_rp_before
  FROM public.room_participants rp1
  JOIN public.room_participants rp2 ON rp2.room_id = rp1.room_id
  WHERE rp1.profile_id IN (v_ex_group_peer, v_kick_peer) AND rp2.profile_id = v_bob;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_ex_group_peer, 'role', 'authenticated')::TEXT, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    PERFORM public.get_or_create_direct_room(v_bob, 'normal', TRUE);
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  -- Interleaving sekuensial: keluarkan v_kick_peer sebelum pembuatan DM baru
  UPDATE public.room_participants
  SET deleted_at = NOW()
  WHERE room_id = v_group_room AND profile_id = v_kick_peer;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_kick_peer, 'role', 'authenticated')::TEXT, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    PERFORM public.get_or_create_direct_room(v_bob, 'normal', TRUE);
    v_st2 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_st2 = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_uc_after
  FROM public.user_contacts
  WHERE (user_id IN (v_ex_group_peer, v_kick_peer) AND contact_user_id = v_bob)
     OR (user_id = v_bob AND contact_user_id IN (v_ex_group_peer, v_kick_peer));
  SELECT COUNT(*)::INT INTO v_rp_after
  FROM public.room_participants rp1
  JOIN public.room_participants rp2 ON rp2.room_id = rp1.room_id
  WHERE rp1.profile_id IN (v_ex_group_peer, v_kick_peer) AND rp2.profile_id = v_bob;

  -- Room lama milik anggota yang sudah keluar dari grup tetap dapat dibuka
  INSERT INTO public.chat_rooms (id, room_type) VALUES (v_old_grp_dm, 'normal');
  INSERT INTO public.room_participants (room_id, profile_id, deleted_at) VALUES
    (v_old_grp_dm, v_kick_peer, NOW() - INTERVAL '1 hour'),
    (v_old_grp_dm, v_oneway_ba, NULL);
  v_room_id := NULL;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_kick_peer, 'role', 'authenticated')::TEXT, true);
  SET LOCAL ROLE authenticated;
  v_room_id := public.get_or_create_direct_room(v_oneway_ba, 'normal', TRUE);
  RESET ROLE;

  INSERT INTO _probe_188_results VALUES (
    '18_anggota_grup_keluar_direct_room_ditolak',
    CASE WHEN v_sqlstate = '42501'
          AND v_st2 = '42501'
          AND v_uc_after = v_uc_before
          AND v_rp_after = v_rp_before
          AND v_room_id = v_old_grp_dm
      THEN 'PASS' ELSE 'FAIL' END,
    format('exited=%s kicked=%s uc_delta=%s rp_delta=%s old_dm_ok=%s',
      v_sqlstate, v_st2, v_uc_after - v_uc_before, v_rp_after - v_rp_before,
      (v_room_id = v_old_grp_dm))
  );

  -- ── 19: Matriks DELETE chat_requests (pengirim/penerima/pihak ketiga x pending/accepted) ─
  INSERT INTO public.chat_requests (id, sender_id, receiver_id, invitation_note, status)
  VALUES (v_del_pend_id, v_stranger, v_bob, 'Uji batal kirim pending 189.', 'pending');

  v_rows_r := -1; v_rows_t := -1; v_rows_s := -1;
  v_rows_acc_s := -1; v_rows_acc_r := -1; v_rows_acc_t := -1;

  -- (1) Penerima DELETE pending -> ditolak
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_bob, 'role', 'authenticated')::TEXT, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    DELETE FROM public.chat_requests WHERE id = v_del_pend_id;
    GET DIAGNOSTICS v_rows_r = ROW_COUNT;
    v_st2 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_st2 = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  -- (2) Pihak ketiga DELETE pending -> ditolak
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_alice, 'role', 'authenticated')::TEXT, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    DELETE FROM public.chat_requests WHERE id = v_del_pend_id;
    GET DIAGNOSTICS v_rows_t = ROW_COUNT;
    v_st3 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_st3 = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  -- (3) Pengirim DELETE pending -> BERHASIL tepat 1 baris
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::TEXT, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    DELETE FROM public.chat_requests WHERE id = v_del_pend_id;
    GET DIAGNOSTICS v_rows_s = ROW_COUNT;
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_cnt_pend FROM public.chat_requests WHERE id = v_del_pend_id;

  -- (4) Pengirim DELETE accepted (v_req_id dari skenario 06) -> ditolak
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_alice, 'role', 'authenticated')::TEXT, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    DELETE FROM public.chat_requests WHERE id = v_req_id;
    GET DIAGNOSTICS v_rows_acc_s = ROW_COUNT;
    v_st4 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_st4 = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  -- (5) Penerima DELETE accepted -> ditolak
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_bob, 'role', 'authenticated')::TEXT, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    DELETE FROM public.chat_requests WHERE id = v_req_id;
    GET DIAGNOSTICS v_rows_acc_r = ROW_COUNT;
    v_st5 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_st5 = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  -- (6) Pihak ketiga DELETE accepted -> ditolak
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_stranger, 'role', 'authenticated')::TEXT, true);
  BEGIN
    SET LOCAL ROLE authenticated;
    DELETE FROM public.chat_requests WHERE id = v_req_id;
    GET DIAGNOSTICS v_rows_acc_t = ROW_COUNT;
    v_st6 := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_st6 = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_cnt_acc FROM public.chat_requests WHERE id = v_req_id;

  INSERT INTO _probe_188_results VALUES (
    '19_delete_chat_requests_matrix_tiga_aktor',
    CASE WHEN ((v_st2 = 'NO_ERROR' AND v_rows_r = 0) OR v_st2 = '42501')
          AND ((v_st3 = 'NO_ERROR' AND v_rows_t = 0) OR v_st3 = '42501')
          AND (v_sqlstate = 'NO_ERROR' AND v_rows_s = 1 AND v_cnt_pend = 0)
          AND ((v_st4 = 'NO_ERROR' AND v_rows_acc_s = 0) OR v_st4 = '42501')
          AND ((v_st5 = 'NO_ERROR' AND v_rows_acc_r = 0) OR v_st5 = '42501')
          AND ((v_st6 = 'NO_ERROR' AND v_rows_acc_t = 0) OR v_st6 = '42501')
          AND v_cnt_acc = 1
      THEN 'PASS' ELSE 'FAIL' END,
    format('pend(s/r/t)=%s/%s/%s(%s/%s/%s) rem_p=%s acc(s/r/t)=%s/%s/%s(%s/%s/%s) rem_a=%s',
      v_rows_s, v_rows_r, v_rows_t, v_sqlstate, v_st2, v_st3, v_cnt_pend,
      v_rows_acc_s, v_rows_acc_r, v_rows_acc_t, v_st4, v_st5, v_st6, v_cnt_acc)
  );
END $$;

SELECT scenario, status, detail
FROM _probe_188_results
ORDER BY scenario;

ROLLBACK;

-- ==============================================================================
-- Panduan Uji Konkurensi 2-Tab psql (claim vs accept, claim vs block, kick vs DM):
--
-- A. Claim vs Accept:
--   Tab 1 (mulai transaksi tanpa commit):
--     BEGIN;
--     SELECT set_config('request.jwt.claims', json_build_object('sub','<RECEIVER_UUID>','role','authenticated')::TEXT, true);
--     SELECT public.accept_chat_request_bilateral('<PENDING_REQUEST_ID>');
--     -- (belum COMMIT)
--   Tab 2 (sebelum Tab 1 commit -> snapshot belum melihat accepted/bilateral):
--     BEGIN;
--     SELECT set_config('request.jwt.claims', json_build_object('sub','<SENDER_UUID>','role','authenticated')::TEXT, true);
--     SELECT public.claim_v2_prekey_bundle('<RECEIVER_UUID>'); -- wajib gagal 42501
--     ROLLBACK;
--   Tab 1: COMMIT (atau ROLLBACK untuk uji bersih); ulangi Tab 2 sesudah commit -> 1 OTK.
--
-- B. Claim vs Block:
--   Tab 1 (kontak bilateral sudah ada, tahan transaksi blokir):
--     BEGIN;
--     INSERT INTO public.user_blocks (blocker_id, blocked_id) VALUES ('<TARGET_UUID>', '<CALLER_UUID>');
--     COMMIT;
--   Tab 2 (tepat sesudah commit):
--     BEGIN;
--     SELECT set_config('request.jwt.claims', json_build_object('sub','<CALLER_UUID>','role','authenticated')::TEXT, true);
--     SELECT public.claim_v2_prekey_bundle('<TARGET_UUID>'); -- wajib gagal 42501
--     ROLLBACK;
--
-- C. Kick anggota grup vs get_or_create_direct_room (FOR SHARE OF rp_a, rp_b):
--   Tab 1 (keluarkan anggota tanpa commit terlebih dulu):
--     BEGIN;
--     UPDATE public.room_participants
--       SET deleted_at = NOW()
--       WHERE room_id = '<GROUP_ROOM_UUID>' AND profile_id = '<MEMBER_UUID>';
--     -- (belum COMMIT)
--   Tab 2 (langsung memanggil RPC 3 argumen -> menunggu kunci FOR SHARE):
--     BEGIN;
--     SELECT set_config('request.jwt.claims', json_build_object('sub','<MEMBER_UUID>','role','authenticated')::TEXT, true);
--     SELECT public.get_or_create_direct_room('<TARGET_UUID>', 'normal', TRUE);
--   Tab 1: COMMIT -> Tab 2 wajib gagal 42501 tanpa sisa baris chat_rooms/user_contacts
--          (kecuali room lama sudah ada sebelumnya).
-- ==============================================================================
