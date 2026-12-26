-- ==============================================================================
-- Probe SQL Live: Migrasi 194 (Hapus Kontak Opsi 2, Guardian Aktif, SKDM)
--
-- Prasyarat:
--   Migrasi 194_delete_contact_explicit_history_guardian_guard_and_skdm_no_contact.sql
--   sudah diterapkan (live) di atas migrasi 188–193.
-- Hasil diharapkan:
--   Seluruh 13 skenario mengembalikan status = PASS. Seluruh mutasi uji
--   dibungkus BEGIN ... ROLLBACK sehingga tidak meninggalkan data kotor.
--
-- Skenario:
-- 01_mode_keep_ditolak_tanpa_mutasi
-- 02_self_only_hapus_kontak_dan_sembunyikan_pemanggil_lawan_utuh
-- 03_both_sides_hapus_kontak_dan_room_privat_grup_utuh
-- 04_kontak_hanya_grup_bersama_grup_utuh
-- 05_guardian_aktif_dikecualikan_normal_dan_grup_sesuai_aturan
-- 06_guardian_nonaktif_bisa_dibersihkan_saat_both_sides
-- 07_bukan_kontak_tidak_mengubah_apapun
-- 08_hapus_diri_sendiri_ditolak
-- 09_legal_hold_kontak_terhapus_room_bukti_utuh_both_sides
-- 10_idempoten_penghapusan_kedua_kosong_tanpa_error
-- 11_skdm_grup_pasca_hapus_kontak_tidak_hidupkan_kontak
-- 12_anon_dan_public_tidak_bisa_execute
-- 13_legal_hold_guardian_aktif_kontak_terhapus_semua_room_utuh_self_only
-- ==============================================================================

BEGIN;

CREATE TEMP TABLE _probe_194_results (
  scenario TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  detail TEXT NOT NULL
) ON COMMIT DROP;

DO $$
DECLARE
  v_a UUID := gen_random_uuid();
  v_b UUID := gen_random_uuid();
  v_third UUID := gen_random_uuid();
  v_stranger UUID := gen_random_uuid();
  v_hold_peer UUID := gen_random_uuid();
  v_hold_guard_peer UUID := gen_random_uuid();
  v_g_only_peer UUID := gen_random_uuid();
  v_guard_active_peer UUID := gen_random_uuid();
  v_guard_expired_peer UUID := gen_random_uuid();
  v_keep_peer UUID := gen_random_uuid();
  v_self_peer UUID := gen_random_uuid();

  v_dm_keep UUID := gen_random_uuid();
  v_dm_self UUID := gen_random_uuid();
  v_dm_both UUID := gen_random_uuid();
  v_dm_guard_act UUID := gen_random_uuid();
  v_room_guard_act UUID := gen_random_uuid();
  v_room_guard_exp UUID := gen_random_uuid();
  v_dm_stranger UUID := gen_random_uuid();
  v_dm_hold UUID := gen_random_uuid();
  v_dm_hold_guard UUID := gen_random_uuid();
  v_room_hold_guard UUID := gen_random_uuid();
  v_grp_shared UUID := gen_random_uuid();
  v_grp_only UUID := gen_random_uuid();
  v_skdm_room UUID;

  v_msg_keep UUID := gen_random_uuid();
  v_msg_self UUID := gen_random_uuid();
  v_msg_both UUID := gen_random_uuid();
  v_msg_grp UUID := gen_random_uuid();
  v_msg_grp_only UUID := gen_random_uuid();
  v_msg_guard_act UUID := gen_random_uuid();
  v_msg_guard_exp UUID := gen_random_uuid();
  v_msg_stranger UUID := gen_random_uuid();
  v_msg_hold UUID := gen_random_uuid();
  v_msg_hold_guard_dm UUID := gen_random_uuid();
  v_msg_hold_guard_room UUID := gen_random_uuid();

  v_call_self UUID := gen_random_uuid();
  v_call_both UUID := gen_random_uuid();

  v_res JSONB;
  v_res2 JSONB;
  v_sqlstate TEXT;
  v_uc_cnt INT;
  v_cr_cnt INT;
  v_room_cnt INT;
  v_msg_cnt INT;
  v_call_cnt INT;
  v_hm_caller INT;
  v_hm_peer INT;
  v_hc_caller INT;
  v_caller_del TIMESTAMPTZ;
  v_peer_del TIMESTAMPTZ;
  v_guard_cnt INT;
  v_blk_cnt INT;
  v_old_1arg_dropped BOOLEAN;
  v_priv_pub BOOLEAN;
  v_priv_anon BOOLEAN;
  v_priv_auth BOOLEAN;
  v_priv_sr BOOLEAN;
BEGIN
  -- ── Seed pengguna uji ──────────────────────────────────────────────────────
  INSERT INTO auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at
  ) VALUES
    (v_a,                  'authenticated', 'authenticated', 'p194_a_'  || v_a::TEXT                  || '@example.test', '', NOW(), NOW(), NOW()),
    (v_b,                  'authenticated', 'authenticated', 'p194_b_'  || v_b::TEXT                  || '@example.test', '', NOW(), NOW(), NOW()),
    (v_third,              'authenticated', 'authenticated', 'p194_t_'  || v_third::TEXT              || '@example.test', '', NOW(), NOW(), NOW()),
    (v_stranger,           'authenticated', 'authenticated', 'p194_s_'  || v_stranger::TEXT           || '@example.test', '', NOW(), NOW(), NOW()),
    (v_hold_peer,          'authenticated', 'authenticated', 'p194_h_'  || v_hold_peer::TEXT          || '@example.test', '', NOW(), NOW(), NOW()),
    (v_hold_guard_peer,    'authenticated', 'authenticated', 'p194_hg_' || v_hold_guard_peer::TEXT    || '@example.test', '', NOW(), NOW(), NOW()),
    (v_g_only_peer,        'authenticated', 'authenticated', 'p194_go_' || v_g_only_peer::TEXT        || '@example.test', '', NOW(), NOW(), NOW()),
    (v_guard_active_peer,  'authenticated', 'authenticated', 'p194_ga_' || v_guard_active_peer::TEXT  || '@example.test', '', NOW(), NOW(), NOW()),
    (v_guard_expired_peer, 'authenticated', 'authenticated', 'p194_ge_' || v_guard_expired_peer::TEXT || '@example.test', '', NOW(), NOW(), NOW()),
    (v_keep_peer,          'authenticated', 'authenticated', 'p194_kp_' || v_keep_peer::TEXT          || '@example.test', '', NOW(), NOW(), NOW()),
    (v_self_peer,          'authenticated', 'authenticated', 'p194_sp_' || v_self_peer::TEXT          || '@example.test', '', NOW(), NOW(), NOW())
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.profiles (id, username, email, pin_hash) VALUES
    (v_a,                  'p194_a_'  || left(v_a::TEXT, 8),                  'p194_a_'  || v_a::TEXT                  || '@example.test', repeat('0', 64)),
    (v_b,                  'p194_b_'  || left(v_b::TEXT, 8),                  'p194_b_'  || v_b::TEXT                  || '@example.test', repeat('0', 64)),
    (v_third,              'p194_t_'  || left(v_third::TEXT, 8),              'p194_t_'  || v_third::TEXT              || '@example.test', repeat('0', 64)),
    (v_stranger,           'p194_s_'  || left(v_stranger::TEXT, 8),           'p194_s_'  || v_stranger::TEXT           || '@example.test', repeat('0', 64)),
    (v_hold_peer,          'p194_h_'  || left(v_hold_peer::TEXT, 8),          'p194_h_'  || v_hold_peer::TEXT          || '@example.test', repeat('0', 64)),
    (v_hold_guard_peer,    'p194_hg_' || left(v_hold_guard_peer::TEXT, 8),    'p194_hg_' || v_hold_guard_peer::TEXT    || '@example.test', repeat('0', 64)),
    (v_g_only_peer,        'p194_go_' || left(v_g_only_peer::TEXT, 8),        'p194_go_' || v_g_only_peer::TEXT        || '@example.test', repeat('0', 64)),
    (v_guard_active_peer,  'p194_ga_' || left(v_guard_active_peer::TEXT, 8),  'p194_ga_' || v_guard_active_peer::TEXT  || '@example.test', repeat('0', 64)),
    (v_guard_expired_peer, 'p194_ge_' || left(v_guard_expired_peer::TEXT, 8), 'p194_ge_' || v_guard_expired_peer::TEXT || '@example.test', repeat('0', 64)),
    (v_keep_peer,          'p194_kp_' || left(v_keep_peer::TEXT, 8),          'p194_kp_' || v_keep_peer::TEXT          || '@example.test', repeat('0', 64)),
    (v_self_peer,          'p194_sp_' || left(v_self_peer::TEXT, 8),          'p194_sp_' || v_self_peer::TEXT          || '@example.test', repeat('0', 64))
  ON CONFLICT (id) DO NOTHING;

  UPDATE public.profiles SET chat_invitation_mode = 'approved_only'
  WHERE id IN (v_a, v_b, v_third, v_stranger, v_hold_peer, v_hold_guard_peer, v_g_only_peer, v_guard_active_peer, v_guard_expired_peer, v_keep_peer, v_self_peer);

  UPDATE public.profiles SET legal_hold_active = TRUE
  WHERE id IN (v_hold_peer, v_hold_guard_peer);

  -- Seed kontak dua arah + chat_requests + blokir pihak ketiga
  INSERT INTO public.user_contacts (user_id, contact_user_id) VALUES
    (v_a, v_keep_peer),          (v_keep_peer, v_a),
    (v_a, v_self_peer),          (v_self_peer, v_a),
    (v_a, v_b),                  (v_b, v_a),
    (v_a, v_g_only_peer),        (v_g_only_peer, v_a),
    (v_a, v_guard_active_peer),  (v_guard_active_peer, v_a),
    (v_a, v_guard_expired_peer), (v_guard_expired_peer, v_a),
    (v_a, v_hold_peer),          (v_hold_peer, v_a),
    (v_a, v_hold_guard_peer),    (v_hold_guard_peer, v_a),
    (v_a, v_third),              (v_third, v_a);

  INSERT INTO public.chat_requests (sender_id, receiver_id, invitation_note, status) VALUES
    (v_a, v_keep_peer,          'Undangan keep.',              'accepted'),
    (v_a, v_self_peer,          'Undangan self.',              'accepted'),
    (v_a, v_b,                  'Undangan both.',              'accepted'),
    (v_b, v_a,                  'Undangan balik both.',        'rejected'),
    (v_a, v_guard_active_peer,  'Undangan guard aktif.',       'accepted'),
    (v_a, v_hold_peer,          'Undangan legal hold.',        'accepted'),
    (v_hold_peer, v_a,          'Undangan balik legal hold.',  'rejected'),
    (v_a, v_hold_guard_peer,    'Undangan hold guardian.',     'accepted');

  INSERT INTO public.guardians (owner_id, guardian_id, status) VALUES
    (v_a, v_guard_active_peer,  'active'),
    (v_a, v_guard_expired_peer, 'expired'),
    (v_a, v_hold_guard_peer,    'active');

  INSERT INTO public.user_blocks (blocker_id, blocked_id) VALUES
    (v_a, v_stranger);

  -- Seed rooms
  INSERT INTO public.chat_rooms (id, room_type, name, created_by) VALUES
    (v_dm_keep,         'normal',   NULL,         v_a),
    (v_dm_self,         'normal',   NULL,         v_a),
    (v_dm_both,         'normal',   NULL,         v_a),
    (v_dm_guard_act,    'normal',   NULL,         v_a),
    (v_room_guard_act,  'guardian', NULL,         v_a),
    (v_room_guard_exp,  'guardian', NULL,         v_a),
    (v_dm_stranger,     'normal',   NULL,         v_a),
    (v_dm_hold,         'normal',   NULL,         v_a),
    (v_dm_hold_guard,   'normal',   NULL,         v_a),
    (v_room_hold_guard, 'guardian', NULL,         v_a),
    (v_grp_shared,      'group',    'Grup 194',   v_a),
    (v_grp_only,        'group',    'Grup Only',  v_a);

  INSERT INTO public.room_participants (room_id, profile_id, role) VALUES
    (v_dm_keep,         v_a, 'member'), (v_dm_keep,         v_keep_peer, 'member'),
    (v_dm_self,         v_a, 'member'), (v_dm_self,         v_self_peer, 'member'),
    (v_dm_both,         v_a, 'member'), (v_dm_both,         v_b, 'member'),
    (v_dm_guard_act,    v_a, 'member'), (v_dm_guard_act,    v_guard_active_peer, 'member'),
    (v_room_guard_act,  v_a, 'member'), (v_room_guard_act,  v_guard_active_peer, 'member'),
    (v_room_guard_exp,  v_a, 'member'), (v_room_guard_exp,  v_guard_expired_peer, 'member'),
    (v_dm_stranger,     v_a, 'member'), (v_dm_stranger,     v_stranger, 'member'),
    (v_dm_hold,         v_a, 'member'), (v_dm_hold,         v_hold_peer, 'member'),
    (v_dm_hold_guard,   v_a, 'member'), (v_dm_hold_guard,   v_hold_guard_peer, 'member'),
    (v_room_hold_guard, v_a, 'member'), (v_room_hold_guard, v_hold_guard_peer, 'member'),
    (v_grp_shared,      v_a, 'owner'),  (v_grp_shared,      v_b, 'member'), (v_grp_shared, v_keep_peer, 'member'), (v_grp_shared, v_guard_active_peer, 'member'),
    (v_grp_only,        v_a, 'owner'),  (v_grp_only,        v_g_only_peer, 'member');

  INSERT INTO public.messages (id, room_id, sender_id, content, msg_type) VALUES
    (v_msg_keep,            v_dm_keep,         v_a, 'keep',          'text'),
    (v_msg_self,            v_dm_self,         v_a, 'self',          'text'),
    (v_msg_both,            v_dm_both,         v_a, 'both',          'text'),
    (v_msg_grp,             v_grp_shared,      v_a, 'grp',           'text'),
    (v_msg_grp_only,        v_grp_only,        v_a, 'grp-only',      'text'),
    (v_msg_guard_act,       v_room_guard_act,  v_a, 'guard-act',     'text'),
    (v_msg_guard_exp,       v_room_guard_exp,  v_a, 'guard-exp',     'text'),
    (v_msg_stranger,        v_dm_stranger,     v_a, 'stranger',      'text'),
    (v_msg_hold,            v_dm_hold,         v_a, 'hold',          'text'),
    (v_msg_hold_guard_dm,   v_dm_hold_guard,   v_a, 'hold-guard-dm', 'text'),
    (v_msg_hold_guard_room, v_room_hold_guard, v_a, 'hold-guard-rm', 'text');

  INSERT INTO public.calls (id, room_id, caller_id, receiver_id, call_type, status) VALUES
    (v_call_self, v_dm_self, v_a, v_self_peer, 'voice', 'ended'),
    (v_call_both, v_dm_both, v_a, v_b,         'voice', 'ended');

  -- ── 01: mode 'keep' ditolak (22023) tanpa mutasi apapun ──
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_a, 'role', 'authenticated')::TEXT, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    PERFORM public.delete_contact_and_chat(v_keep_peer, 'keep');
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_uc_cnt FROM public.user_contacts
  WHERE (user_id = v_a AND contact_user_id = v_keep_peer) OR (user_id = v_keep_peer AND contact_user_id = v_a);
  SELECT COUNT(*)::INT INTO v_cr_cnt FROM public.chat_requests
  WHERE (sender_id = v_a AND receiver_id = v_keep_peer) OR (sender_id = v_keep_peer AND receiver_id = v_a);
  SELECT COUNT(*)::INT INTO v_room_cnt FROM public.chat_rooms WHERE id = v_dm_keep;
  SELECT COUNT(*)::INT INTO v_msg_cnt FROM public.messages WHERE id IN (v_msg_keep, v_msg_grp);
  SELECT deleted_at INTO v_caller_del FROM public.room_participants WHERE room_id = v_dm_keep AND profile_id = v_a;

  INSERT INTO _probe_194_results VALUES (
    '01_mode_keep_ditolak_tanpa_mutasi',
    CASE WHEN v_sqlstate = '22023'
          AND v_uc_cnt = 2 AND v_cr_cnt = 1
          AND v_room_cnt = 1 AND v_msg_cnt = 2 AND v_caller_del IS NULL
      THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s uc=%s cr=%s room=%s msg=%s caller_del=%s', v_sqlstate, v_uc_cnt, v_cr_cnt, v_room_cnt, v_msg_cnt, v_caller_del)
  );

  -- ── 02: mode 'self_only' — kontak hilang 2 arah, room disembunyikan pemanggil saja ──
  SET LOCAL ROLE authenticated;
  v_res := public.delete_contact_and_chat(v_self_peer, 'self_only');
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_uc_cnt FROM public.user_contacts
  WHERE (user_id = v_a AND contact_user_id = v_self_peer) OR (user_id = v_self_peer AND contact_user_id = v_a);
  SELECT COUNT(*)::INT INTO v_room_cnt FROM public.chat_rooms WHERE id = v_dm_self;
  SELECT deleted_at INTO v_caller_del FROM public.room_participants WHERE room_id = v_dm_self AND profile_id = v_a;
  SELECT deleted_at INTO v_peer_del FROM public.room_participants WHERE room_id = v_dm_self AND profile_id = v_self_peer;
  SELECT COUNT(*)::INT INTO v_hm_caller FROM public.hidden_messages WHERE profile_id = v_a AND message_id = v_msg_self;
  SELECT COUNT(*)::INT INTO v_hm_peer FROM public.hidden_messages WHERE profile_id = v_self_peer AND message_id = v_msg_self;
  SELECT COUNT(*)::INT INTO v_hc_caller FROM public.hidden_calls WHERE profile_id = v_a AND call_id = v_call_self;

  INSERT INTO _probe_194_results VALUES (
    '02_self_only_hapus_kontak_dan_sembunyikan_pemanggil_lawan_utuh',
    CASE WHEN (v_res->>'deleted')::BOOLEAN = TRUE
          AND (v_res->'cleared_room_ids') @> jsonb_build_array(v_dm_self::TEXT)
          AND jsonb_array_length(v_res->'deleted_room_ids') = 0
          AND v_uc_cnt = 0 AND v_room_cnt = 1
          AND v_caller_del IS NOT NULL AND v_peer_del IS NULL
          AND v_hm_caller = 1 AND v_hm_peer = 0 AND v_hc_caller = 1
      THEN 'PASS' ELSE 'FAIL' END,
    format('uc=%s room=%s hm_a=%s hm_p=%s hc_a=%s peer_del=%s res=%s', v_uc_cnt, v_room_cnt, v_hm_caller, v_hm_peer, v_hc_caller, v_peer_del, v_res)
  );

  -- ── 03: mode 'both_sides' — kontak + room privat + pesan + panggilan hilang, grup utuh ──
  SET LOCAL ROLE authenticated;
  v_res := public.delete_contact_and_chat(v_b, 'both_sides');
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_uc_cnt FROM public.user_contacts
  WHERE (user_id = v_a AND contact_user_id = v_b) OR (user_id = v_b AND contact_user_id = v_a);
  SELECT COUNT(*)::INT INTO v_cr_cnt FROM public.chat_requests
  WHERE (sender_id = v_a AND receiver_id = v_b) OR (sender_id = v_b AND receiver_id = v_a);
  SELECT COUNT(*)::INT INTO v_room_cnt FROM public.chat_rooms WHERE id = v_dm_both;
  SELECT COUNT(*)::INT INTO v_msg_cnt FROM public.messages WHERE id = v_msg_both;
  SELECT COUNT(*)::INT INTO v_call_cnt FROM public.calls WHERE id = v_call_both;
  SELECT COUNT(*)::INT INTO v_hm_peer FROM public.messages WHERE id = v_msg_grp;
  SELECT COUNT(*)::INT INTO v_blk_cnt FROM public.user_blocks WHERE blocker_id = v_a AND blocked_id = v_stranger;

  INSERT INTO _probe_194_results VALUES (
    '03_both_sides_hapus_kontak_dan_room_privat_grup_utuh',
    CASE WHEN (v_res->>'deleted')::BOOLEAN = TRUE
          AND (v_res->'deleted_room_ids') @> jsonb_build_array(v_dm_both::TEXT)
          AND v_uc_cnt = 0 AND v_cr_cnt = 0
          AND v_room_cnt = 0 AND v_msg_cnt = 0 AND v_call_cnt = 0
          AND v_hm_peer = 1 AND v_blk_cnt = 1
      THEN 'PASS' ELSE 'FAIL' END,
    format('uc=%s cr=%s dm=%s msg=%s call=%s grp_msg=%s blk=%s', v_uc_cnt, v_cr_cnt, v_room_cnt, v_msg_cnt, v_call_cnt, v_hm_peer, v_blk_cnt)
  );

  -- ── 04: Kontak hanya grup bersama — grup & peserta & pesan utuh ──
  SET LOCAL ROLE authenticated;
  v_res := public.delete_contact_and_chat(v_g_only_peer, 'both_sides');
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_room_cnt FROM public.chat_rooms WHERE id = v_grp_only;
  SELECT COUNT(*)::INT INTO v_msg_cnt FROM public.messages WHERE id = v_msg_grp_only;
  SELECT COUNT(*)::INT INTO v_uc_cnt FROM public.user_contacts
  WHERE (user_id = v_a AND contact_user_id = v_g_only_peer) OR (user_id = v_g_only_peer AND contact_user_id = v_a);

  INSERT INTO _probe_194_results VALUES (
    '04_kontak_hanya_grup_bersama_grup_utuh',
    CASE WHEN (v_res->>'deleted')::BOOLEAN = TRUE
          AND jsonb_array_length(v_res->'deleted_room_ids') = 0
          AND v_uc_cnt = 0 AND v_room_cnt = 1 AND v_msg_cnt = 1
      THEN 'PASS' ELSE 'FAIL' END,
    format('uc=%s grp=%s grp_msg=%s res=%s', v_uc_cnt, v_room_cnt, v_msg_cnt, v_res)
  );

  -- ── 05: Guardian aktif dikecualikan; DM normal terhapus; baris guardians & grup utuh ──
  SET LOCAL ROLE authenticated;
  v_res := public.delete_contact_and_chat(v_guard_active_peer, 'both_sides');
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_room_cnt FROM public.chat_rooms WHERE id = v_dm_guard_act;
  SELECT COUNT(*)::INT INTO v_msg_cnt FROM public.messages WHERE id = v_msg_guard_act;
  SELECT COUNT(*)::INT INTO v_guard_cnt FROM public.guardians WHERE owner_id = v_a AND guardian_id = v_guard_active_peer AND status = 'active';
  SELECT COUNT(*)::INT INTO v_hm_peer FROM public.messages WHERE id = v_msg_grp;

  INSERT INTO _probe_194_results VALUES (
    '05_guardian_aktif_dikecualikan_normal_dan_grup_sesuai_aturan',
    CASE WHEN (v_res->>'deleted')::BOOLEAN = TRUE
          AND (v_res->'deleted_room_ids') @> jsonb_build_array(v_dm_guard_act::TEXT)
          AND (v_res->'preserved_guardian_room_ids') @> jsonb_build_array(v_room_guard_act::TEXT)
          AND NOT ((v_res->'deleted_room_ids') @> jsonb_build_array(v_room_guard_act::TEXT))
          AND v_room_cnt = 0 AND v_msg_cnt = 1 AND v_guard_cnt = 1 AND v_hm_peer = 1
      THEN 'PASS' ELSE 'FAIL' END,
    format('dm=%s guard_msg=%s guard_row=%s grp_msg=%s res=%s', v_room_cnt, v_msg_cnt, v_guard_cnt, v_hm_peer, v_res)
  );

  -- ── 06: Guardian nonaktif (expired) tetap dibersihkan saat both_sides ──
  SET LOCAL ROLE authenticated;
  v_res := public.delete_contact_and_chat(v_guard_expired_peer, 'both_sides');
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_room_cnt FROM public.chat_rooms WHERE id = v_room_guard_exp;
  SELECT COUNT(*)::INT INTO v_msg_cnt FROM public.messages WHERE id = v_msg_guard_exp;
  SELECT COUNT(*)::INT INTO v_guard_cnt FROM public.guardians WHERE owner_id = v_a AND guardian_id = v_guard_expired_peer;

  INSERT INTO _probe_194_results VALUES (
    '06_guardian_nonaktif_bisa_dibersihkan_saat_both_sides',
    CASE WHEN (v_res->>'deleted')::BOOLEAN = TRUE
          AND (v_res->'deleted_room_ids') @> jsonb_build_array(v_room_guard_exp::TEXT)
          AND jsonb_array_length(v_res->'preserved_guardian_room_ids') = 0
          AND v_room_cnt = 0 AND v_msg_cnt = 0 AND v_guard_cnt = 1
      THEN 'PASS' ELSE 'FAIL' END,
    format('guard_exp_room=%s msg=%s guard_row=%s', v_room_cnt, v_msg_cnt, v_guard_cnt)
  );

  -- ── 07: Bukan kontak — tidak mengubah room/pesan apapun ──
  SET LOCAL ROLE authenticated;
  v_res := public.delete_contact_and_chat(v_stranger, 'both_sides');
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_room_cnt FROM public.chat_rooms WHERE id = v_dm_stranger;
  SELECT COUNT(*)::INT INTO v_msg_cnt FROM public.messages WHERE id = v_msg_stranger;

  INSERT INTO _probe_194_results VALUES (
    '07_bukan_kontak_tidak_mengubah_apapun',
    CASE WHEN (v_res->>'deleted')::BOOLEAN = FALSE
          AND jsonb_array_length(v_res->'deleted_room_ids') = 0
          AND v_room_cnt = 1 AND v_msg_cnt = 1
      THEN 'PASS' ELSE 'FAIL' END,
    format('room=%s msg=%s res=%s', v_room_cnt, v_msg_cnt, v_res)
  );

  -- ── 08: Hapus diri sendiri ditolak ──
  SET LOCAL ROLE authenticated;
  BEGIN
    PERFORM public.delete_contact_and_chat(v_a, 'self_only');
    v_sqlstate := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_sqlstate = RETURNED_SQLSTATE;
  END;
  RESET ROLE;

  INSERT INTO _probe_194_results VALUES (
    '08_hapus_diri_sendiri_ditolak',
    CASE WHEN v_sqlstate = '22023' THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s', v_sqlstate)
  );

  -- ── 09: Legal Hold — kontak & undangan terhapus 2 arah, room bukti & pesan utuh (both_sides) ──
  SET LOCAL ROLE authenticated;
  v_res := public.delete_contact_and_chat(v_hold_peer, 'both_sides');
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_uc_cnt FROM public.user_contacts
  WHERE (user_id = v_a AND contact_user_id = v_hold_peer) OR (user_id = v_hold_peer AND contact_user_id = v_a);
  SELECT COUNT(*)::INT INTO v_cr_cnt FROM public.chat_requests
  WHERE (sender_id = v_a AND receiver_id = v_hold_peer) OR (sender_id = v_hold_peer AND receiver_id = v_a);
  SELECT COUNT(*)::INT INTO v_room_cnt FROM public.chat_rooms WHERE id = v_dm_hold;
  SELECT COUNT(*)::INT INTO v_msg_cnt FROM public.messages WHERE id = v_msg_hold;
  SELECT deleted_at INTO v_caller_del FROM public.room_participants WHERE room_id = v_dm_hold AND profile_id = v_a;
  SELECT COUNT(*)::INT INTO v_hm_caller FROM public.hidden_messages WHERE profile_id = v_a AND message_id = v_msg_hold;

  INSERT INTO _probe_194_results VALUES (
    '09_legal_hold_kontak_terhapus_room_bukti_utuh_both_sides',
    CASE WHEN (v_res->>'deleted')::BOOLEAN = TRUE
          AND v_res->>'history_mode' = 'both_sides'
          AND jsonb_array_length(v_res->'deleted_room_ids') = 0
          AND jsonb_array_length(v_res->'cleared_room_ids') = 0
          AND jsonb_array_length(v_res->'preserved_guardian_room_ids') = 0
          AND (v_res->'preserved_legal_hold_room_ids') @> jsonb_build_array(v_dm_hold::TEXT)
          AND v_uc_cnt = 0 AND v_cr_cnt = 0
          AND v_room_cnt = 1 AND v_msg_cnt = 1
          AND v_caller_del IS NULL AND v_hm_caller = 0
      THEN 'PASS' ELSE 'FAIL' END,
    format('uc=%s cr=%s room=%s msg=%s caller_del=%s hm=%s res=%s',
      v_uc_cnt, v_cr_cnt, v_room_cnt, v_msg_cnt, v_caller_del, v_hm_caller, v_res)
  );

  -- ── 10: Idempoten — penghapusan kedua untuk v_b kembali kosong tanpa error ──
  SET LOCAL ROLE authenticated;
  v_res2 := public.delete_contact_and_chat(v_b, 'both_sides');
  RESET ROLE;

  INSERT INTO _probe_194_results VALUES (
    '10_idempoten_penghapusan_kedua_kosong_tanpa_error',
    CASE WHEN (v_res2->>'deleted')::BOOLEAN = FALSE
          AND jsonb_array_length(v_res2->'deleted_room_ids') = 0
          AND jsonb_array_length(v_res2->'cleared_room_ids') = 0
          AND jsonb_array_length(v_res2->'preserved_legal_hold_room_ids') = 0
      THEN 'PASS' ELSE 'FAIL' END,
    format('res=%s', v_res2)
  );

  -- ── 11: SKDM grup pasca hapus kontak tidak menghidupkan user_contacts lagi ──
  SET LOCAL ROLE authenticated;
  v_skdm_room := public.get_or_create_direct_room(v_b, 'normal', TRUE);
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_uc_cnt FROM public.user_contacts
  WHERE (user_id = v_a AND contact_user_id = v_b) OR (user_id = v_b AND contact_user_id = v_a);

  INSERT INTO _probe_194_results VALUES (
    '11_skdm_grup_pasca_hapus_kontak_tidak_hidupkan_kontak',
    CASE WHEN v_skdm_room IS NOT NULL AND v_uc_cnt = 0 THEN 'PASS' ELSE 'FAIL' END,
    format('skdm_room=%s uc_after=%s', COALESCE(v_skdm_room::TEXT, 'null'), v_uc_cnt)
  );

  -- ── 12: anon/PUBLIC/service_role & definisi lama 1-argumen ──
  v_old_1arg_dropped := (to_regprocedure('public.delete_contact_and_chat(uuid)') IS NULL);
  SELECT NOT EXISTS (
    SELECT 1
    FROM pg_proc p
    CROSS JOIN LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
    WHERE p.oid = 'public.delete_contact_and_chat(uuid, text)'::regprocedure
      AND a.grantee = 0
      AND a.privilege_type = 'EXECUTE'
  ) INTO v_priv_pub;
  v_priv_anon := NOT has_function_privilege('anon', 'public.delete_contact_and_chat(uuid, text)', 'EXECUTE');
  v_priv_auth := has_function_privilege('authenticated', 'public.delete_contact_and_chat(uuid, text)', 'EXECUTE');
  v_priv_sr := NOT has_function_privilege('service_role', 'public.delete_contact_and_chat(uuid, text)', 'EXECUTE');

  INSERT INTO _probe_194_results VALUES (
    '12_anon_dan_public_tidak_bisa_execute',
    CASE WHEN v_old_1arg_dropped AND v_priv_pub AND v_priv_anon AND v_priv_auth
      THEN 'PASS' ELSE 'FAIL' END,
    format('dropped_1arg=%s no_pub=%s no_anon=%s auth=%s no_sr_explicit=%s',
      v_old_1arg_dropped, v_priv_pub, v_priv_anon, v_priv_auth, v_priv_sr)
  );

  -- ── 13: Legal Hold + Guardian aktif (self_only) — kontak hilang, semua room & pesan utuh, tidak dobel ──
  SET LOCAL ROLE authenticated;
  v_res := public.delete_contact_and_chat(v_hold_guard_peer, 'self_only');
  RESET ROLE;

  SELECT COUNT(*)::INT INTO v_uc_cnt FROM public.user_contacts
  WHERE (user_id = v_a AND contact_user_id = v_hold_guard_peer) OR (user_id = v_hold_guard_peer AND contact_user_id = v_a);
  SELECT COUNT(*)::INT INTO v_cr_cnt FROM public.chat_requests
  WHERE (sender_id = v_a AND receiver_id = v_hold_guard_peer) OR (sender_id = v_hold_guard_peer AND receiver_id = v_a);
  SELECT COUNT(*)::INT INTO v_room_cnt FROM public.chat_rooms WHERE id IN (v_dm_hold_guard, v_room_hold_guard);
  SELECT COUNT(*)::INT INTO v_msg_cnt FROM public.messages WHERE id IN (v_msg_hold_guard_dm, v_msg_hold_guard_room);
  SELECT COUNT(*)::INT INTO v_hm_caller FROM public.hidden_messages
  WHERE profile_id = v_a AND message_id IN (v_msg_hold_guard_dm, v_msg_hold_guard_room);
  SELECT COUNT(*)::INT INTO v_guard_cnt FROM public.guardians
  WHERE owner_id = v_a AND guardian_id = v_hold_guard_peer AND status = 'active';
  SELECT deleted_at INTO v_caller_del FROM public.room_participants
  WHERE room_id = v_dm_hold_guard AND profile_id = v_a;
  SELECT deleted_at INTO v_peer_del FROM public.room_participants
  WHERE room_id = v_room_hold_guard AND profile_id = v_a;

  INSERT INTO _probe_194_results VALUES (
    '13_legal_hold_guardian_aktif_kontak_terhapus_semua_room_utuh_self_only',
    CASE WHEN (v_res->>'deleted')::BOOLEAN = TRUE
          AND v_res->>'history_mode' = 'self_only'
          AND jsonb_array_length(v_res->'deleted_room_ids') = 0
          AND jsonb_array_length(v_res->'cleared_room_ids') = 0
          AND (v_res->'preserved_legal_hold_room_ids') @> jsonb_build_array(v_dm_hold_guard::TEXT)
          AND NOT ((v_res->'preserved_legal_hold_room_ids') @> jsonb_build_array(v_room_hold_guard::TEXT))
          AND (v_res->'preserved_guardian_room_ids') @> jsonb_build_array(v_room_hold_guard::TEXT)
          AND NOT ((v_res->'preserved_guardian_room_ids') @> jsonb_build_array(v_dm_hold_guard::TEXT))
          AND v_uc_cnt = 0 AND v_cr_cnt = 0
          AND v_room_cnt = 2 AND v_msg_cnt = 2
          AND v_hm_caller = 0 AND v_caller_del IS NULL AND v_peer_del IS NULL
          AND v_guard_cnt = 1
      THEN 'PASS' ELSE 'FAIL' END,
    format('uc=%s cr=%s rooms=%s msgs=%s hm=%s dm_del=%s guard_del=%s guard_row=%s res=%s',
      v_uc_cnt, v_cr_cnt, v_room_cnt, v_msg_cnt, v_hm_caller, v_caller_del, v_peer_del, v_guard_cnt, v_res)
  );
END $$;

SELECT scenario, status, detail
FROM _probe_194_results
ORDER BY scenario;

ROLLBACK;
