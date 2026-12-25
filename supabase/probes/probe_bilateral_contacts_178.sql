-- ==============================================================================
-- Probe SQL Live: Migrasi 178 (Bilateral Contacts & accept_chat_request_bilateral)
--
-- Aman dijalankan di Supabase SQL Editor atau `psql` sesudah migrasi 178
-- diterapkan. Seluruh mutasi uji dibungkus BEGIN ... ROLLBACK.
-- ==============================================================================

BEGIN;

CREATE TEMP TABLE _probe_results (
  scenario TEXT NOT NULL,
  status TEXT NOT NULL,
  detail TEXT NOT NULL
) ON COMMIT DROP;

DO $$
DECLARE
  v_sender   UUID := gen_random_uuid();
  v_receiver UUID := gen_random_uuid();
  v_outsider UUID := gen_random_uuid();
  v_req_id   UUID := gen_random_uuid();
  v_res      JSONB;
  v_count    INT;
  v_pub_ok   BOOLEAN;
  v_rpc_ok   BOOLEAN;
  v_status   TEXT;
  v_err_s    TEXT;
  v_err_o    TEXT;
  v_room_id  UUID;
BEGIN
  -- 01: Cek RPC & publikasi supabase_realtime
  SELECT EXISTS (
    SELECT 1
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'accept_chat_request_bilateral'
  ) INTO v_rpc_ok;

  SELECT EXISTS (
    SELECT 1
    FROM pg_publication_tables
    WHERE pubname = 'supabase_realtime'
      AND schemaname = 'public'
      AND tablename = 'user_contacts'
  ) INTO v_pub_ok;

  INSERT INTO _probe_results VALUES (
    '01_rpc_and_publication_present',
    CASE WHEN v_rpc_ok AND v_pub_ok THEN 'PASS' ELSE 'FAIL' END,
    'rpc=' || v_rpc_ok::TEXT || ' realtime=' || v_pub_ok::TEXT
  );

  -- Seed 3 user uji
  INSERT INTO auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at
  ) VALUES
    (v_sender,   'authenticated', 'authenticated', 'c178_s_' || v_sender::TEXT   || '@example.test', '', NOW(), NOW(), NOW()),
    (v_receiver, 'authenticated', 'authenticated', 'c178_r_' || v_receiver::TEXT || '@example.test', '', NOW(), NOW(), NOW()),
    (v_outsider, 'authenticated', 'authenticated', 'c178_o_' || v_outsider::TEXT || '@example.test', '', NOW(), NOW(), NOW())
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.profiles (id, username, email, pin_hash) VALUES
    (v_sender,   'c178_s_' || left(v_sender::TEXT, 8),   'c178_s_' || v_sender::TEXT   || '@example.test', repeat('0', 64)),
    (v_receiver, 'c178_r_' || left(v_receiver::TEXT, 8), 'c178_r_' || v_receiver::TEXT || '@example.test', repeat('0', 64)),
    (v_outsider, 'c178_o_' || left(v_outsider::TEXT, 8), 'c178_o_' || v_outsider::TEXT || '@example.test', repeat('0', 64))
  ON CONFLICT (id) DO NOTHING;

  -- Seed pending chat request sender -> receiver
  INSERT INTO public.chat_requests (id, sender_id, receiver_id, invitation_note, status)
  VALUES (v_req_id, v_sender, v_receiver, 'Halo, mari terhubung untuk uji migrasi 178', 'pending');

  -- 04 (sebelum accept): sender & outsider ditolak 42501
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_sender, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.accept_chat_request_bilateral(v_req_id);
    v_err_s := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    v_err_s := SQLSTATE;
  END;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_outsider, 'role', 'authenticated')::TEXT, true);
  BEGIN
    PERFORM public.accept_chat_request_bilateral(v_req_id);
    v_err_o := 'NO_ERROR';
  EXCEPTION WHEN OTHERS THEN
    v_err_o := SQLSTATE;
  END;

  -- 02: Receiver accept -> status accepted & 2 baris user_contacts
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_receiver, 'role', 'authenticated')::TEXT, true);
  v_res := public.accept_chat_request_bilateral(v_req_id);

  SELECT status INTO v_status FROM public.chat_requests WHERE id = v_req_id;
  SELECT COUNT(*) INTO v_count
  FROM public.user_contacts
  WHERE (user_id = v_receiver AND contact_user_id = v_sender)
     OR (user_id = v_sender AND contact_user_id = v_receiver);

  INSERT INTO _probe_results VALUES (
    '02_accept_bilateral_creates_both_contacts',
    CASE WHEN v_status = 'accepted' AND v_count = 2 AND (v_res->>'success')::BOOLEAN THEN 'PASS' ELSE 'FAIL' END,
    'status=' || COALESCE(v_status, 'null') || ' contacts=' || v_count::TEXT
  );

  -- 03: Idempoten pada panggilan ulang oleh receiver
  v_res := public.accept_chat_request_bilateral(v_req_id);
  SELECT COUNT(*) INTO v_count
  FROM public.user_contacts
  WHERE (user_id = v_receiver AND contact_user_id = v_sender)
     OR (user_id = v_sender AND contact_user_id = v_receiver);

  INSERT INTO _probe_results VALUES (
    '03_accept_idempotent_second_call',
    CASE WHEN v_count = 2 AND (v_res->>'success')::BOOLEAN THEN 'PASS' ELSE 'FAIL' END,
    'contacts=' || v_count::TEXT
  );

  INSERT INTO _probe_results VALUES (
    '04_accept_rejected_for_sender_and_outsider',
    CASE WHEN v_err_s = '42501' AND v_err_o = '42501' THEN 'PASS' ELSE 'FAIL' END,
    'sender_sqlstate=' || v_err_s || ' outsider_sqlstate=' || v_err_o
  );

  -- 05: get_or_create_direct_room('normal') mendaftarkan kedua arah
  -- Fixture dasar sah pasca migrasi 188/189 (user_contacts masih 0 sebelum RPC
  -- agar skenario 05 tetap membuktikan get_or_create_direct_room mendaftarkan 2 arah)
  UPDATE public.profiles
  SET chat_invitation_mode = 'everyone'
  WHERE id = v_outsider;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_sender, 'role', 'authenticated')::TEXT, true);
  v_room_id := public.get_or_create_direct_room(v_outsider, 'normal', true);

  SELECT COUNT(*) INTO v_count
  FROM public.user_contacts
  WHERE (user_id = v_sender AND contact_user_id = v_outsider)
     OR (user_id = v_outsider AND contact_user_id = v_sender);

  INSERT INTO _probe_results VALUES (
    '05_get_or_create_direct_room_bilateral',
    CASE WHEN v_room_id IS NOT NULL AND v_count = 2 THEN 'PASS' ELSE 'FAIL' END,
    'room=' || COALESCE(v_room_id::TEXT, 'null') || ' contacts=' || v_count::TEXT
  );
END;
$$;

SELECT scenario, status, detail FROM _probe_results ORDER BY scenario;

ROLLBACK;
