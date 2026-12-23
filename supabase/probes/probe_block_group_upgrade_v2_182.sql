-- ==============================================================================
-- Probe Verifikasi Live: Migration 182 (Blokir upgrade ruang grup ke Protokol v2)
--
-- Aman dijalankan di Supabase SQL Editor (dibungkus BEGIN ... ROLLBACK sehingga
-- tidak meninggalkan data uji apa pun di produksi).
-- ==============================================================================

BEGIN;

CREATE TEMP TABLE _probe_182_results (
  scenario TEXT,
  status TEXT,
  detail TEXT
) ON COMMIT DROP;

DO $$
DECLARE
  v_owner    UUID := gen_random_uuid();
  v_member   UUID := gen_random_uuid();
  v_outsider UUID := gen_random_uuid();
  v_group_id UUID := gen_random_uuid();
  v_dm_id    UUID := gen_random_uuid();
  v_dummy_pk TEXT := encode(convert_to(repeat('a', 32), 'UTF8'), 'base64');
  v_dummy_pq TEXT := encode(convert_to(repeat('b', 32), 'UTF8'), 'base64');
  v_dummy_sg TEXT := encode(convert_to(repeat('c', 64), 'UTF8'), 'base64');
  v_sqlstate TEXT;
  v_enc_ver  INT;
  v_res      JSONB;
BEGIN
  -- 1. Siapkan 3 profil sintetis (lengkapi email & pin_hash sesuai constraint NOT NULL produksi)
  INSERT INTO public.profiles (
    id, username, email, pin_hash, active_device_id, active_device_epoch
  ) VALUES
    (v_owner,    'p182_o_' || left(v_owner::TEXT, 8),    'p182_o_' || v_owner::TEXT    || '@example.test', 'dummy_pin_hash', 'dev-p182-o', 1),
    (v_member,   'p182_m_' || left(v_member::TEXT, 8),   'p182_m_' || v_member::TEXT   || '@example.test', 'dummy_pin_hash', 'dev-p182-m', 1),
    (v_outsider, 'p182_x_' || left(v_outsider::TEXT, 8), 'p182_x_' || v_outsider::TEXT || '@example.test', 'dummy_pin_hash', 'dev-p182-x', 1);

  -- 2. Siapkan perangkat aktif & bundle v2 valid untuk owner & member
  INSERT INTO public.user_devices (profile_id, device_id, is_active, protocol_v2_active)
  VALUES
    (v_owner,  'dev-p182-o', TRUE, TRUE),
    (v_member, 'dev-p182-m', TRUE, TRUE);

  INSERT INTO public.v2_identity_bundles (
    profile_id, device_id, device_epoch,
    identity_x25519_pub, identity_ed25519_pub,
    signed_prekey_pub, signed_prekey_sig
  ) VALUES
    (v_owner,  'dev-p182-o', 1, v_dummy_pk, v_dummy_pk, v_dummy_pq, v_dummy_sg),
    (v_member, 'dev-p182-m', 1, v_dummy_pk, v_dummy_pk, v_dummy_pq, v_dummy_sg);

  -- 3. Buat 1 grup (v1) & 1 ruang 1:1 (v0)
  INSERT INTO public.chat_rooms (id, room_type, name, created_by, encryption_version)
  VALUES
    (v_group_id, 'group',  'Probe 182 Group', v_owner, 1),
    (v_dm_id,    'normal', NULL,              v_owner, 0);

  INSERT INTO public.room_participants (room_id, profile_id, role)
  VALUES
    (v_group_id, v_owner,  'owner'),
    (v_group_id, v_member, 'member'),
    (v_dm_id,    v_owner,  'member'),
    (v_dm_id,    v_member, 'member');

  -- ── Skenario 01: Owner grup mencoba upgrade langsung via RPC → DITOLAK (42501)
  PERFORM set_config('request.jwt.claim.sub', v_owner::TEXT, TRUE);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner::TEXT, 'role', 'authenticated')::TEXT, TRUE);

  v_sqlstate := 'NONE';
  BEGIN
    PERFORM public.upgrade_room_encryption_v2(v_group_id);
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;

  SELECT encryption_version INTO v_enc_ver FROM public.chat_rooms WHERE id = v_group_id;
  INSERT INTO _probe_182_results VALUES (
    '01_group_owner_upgrade_v2_rejected',
    CASE WHEN v_sqlstate = '42501' AND v_enc_ver = 1 THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s enc_ver=%s', v_sqlstate, v_enc_ver)
  );

  -- ── Skenario 02: Outsider ditolak (42501) & room fiktif (P0002)
  PERFORM set_config('request.jwt.claim.sub', v_outsider::TEXT, TRUE);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_outsider::TEXT, 'role', 'authenticated')::TEXT, TRUE);

  v_sqlstate := 'NONE';
  BEGIN
    PERFORM public.upgrade_room_encryption_v2(v_group_id);
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;

  DECLARE v_missing_state TEXT := 'NONE';
  BEGIN
    PERFORM public.upgrade_room_encryption_v2(gen_random_uuid());
  EXCEPTION WHEN OTHERS THEN
    v_missing_state := SQLSTATE;
  END;

  INSERT INTO _probe_182_results VALUES (
    '02_outsider_rejected_and_missing_p0002',
    CASE WHEN v_sqlstate = '42501' AND v_missing_state = 'P0002' THEN 'PASS' ELSE 'FAIL' END,
    format('outsider=%s missing=%s', v_sqlstate, v_missing_state)
  );

  -- ── Skenario 03: Ruang 1:1 dengan bundle aktif tetap berhasil upgrade ke v2
  PERFORM set_config('request.jwt.claim.sub', v_owner::TEXT, TRUE);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner::TEXT, 'role', 'authenticated')::TEXT, TRUE);

  v_res := public.upgrade_room_encryption_v2(v_dm_id);
  SELECT encryption_version INTO v_enc_ver FROM public.chat_rooms WHERE id = v_dm_id;

  INSERT INTO _probe_182_results VALUES (
    '03_direct_room_upgrade_v2_still_succeeds',
    CASE WHEN (v_res->>'success')::BOOLEAN = TRUE AND v_enc_ver = 2 THEN 'PASS' ELSE 'FAIL' END,
    format('res=%s enc_ver=%s', v_res::TEXT, v_enc_ver)
  );
END $$;

SELECT scenario, status, detail FROM _probe_182_results ORDER BY scenario;

ROLLBACK;
