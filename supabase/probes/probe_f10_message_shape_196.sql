-- ==============================================================================
-- probe_f10_message_shape_196.sql
-- Verifikasi rollback-safe untuk migrasi
--   196_f10_message_shape_and_immutable_classification.sql
--
-- Prasyarat:
--   - Migrasi 174, 147, dan 196 sudah diterapkan di proyek Supabase target.
--   - Dijalankan melalui Supabase SQL Editor atau CLI sebagai role pemilik/postgres.
-- Hasil yang diharapkan:
--   - Seluruh baris scenario berstatus PASS.
--   - Seluruh mutasi di-rollback otomatis (ROLLBACK di akhir).
-- ==============================================================================

BEGIN;

CREATE TEMP TABLE _probe_196_results (
  scenario TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  detail TEXT
) ON COMMIT DROP;

DO $$
DECLARE
  v_a UUID := gen_random_uuid();
  v_b UUID := gen_random_uuid();
  v_room_normal UUID := gen_random_uuid();
  v_room_guardian UUID := gen_random_uuid();
  v_room_group_v1 UUID := gen_random_uuid();
  v_room_v2 UUID := gen_random_uuid();
  v_room_missing UUID := gen_random_uuid();

  v_msg_skdm UUID := gen_random_uuid();
  v_msg_normal UUID := gen_random_uuid();
  v_msg_guardian UUID := gen_random_uuid();
  v_msg_group_v1 UUID := gen_random_uuid();
  v_msg_v2 UUID := gen_random_uuid();
  v_msg_tomb_empty UUID := gen_random_uuid();

  v_fn_shape_secdef BOOLEAN;
  v_fn_imm_secdef BOOLEAN;
  v_trg_shape_ok BOOLEAN;
  v_trg_imm_ok BOOLEAN;
  v_grant_shape_closed BOOLEAN;
  v_grant_imm_closed BOOLEAN;
  v_sqlstate TEXT;
  v_sqlerrm TEXT;
  v_ok INT;
  v_fail INT;
  v_msg_type_after TEXT;
  v_enc_after BOOLEAN;
  v_ctrl_after BOOLEAN;
  v_ver_after INT;
  v_room_after UUID;
  v_sender_after UUID;
  v_created_after TIMESTAMPTZ;
  v_created_before TIMESTAMPTZ;
BEGIN
  -- ── 01. Prasyarat fungsi, trigger, dan grant ──────────────────────────────
  SELECT prosecdef INTO v_fn_shape_secdef
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'enforce_room_encryption_v2';

  SELECT prosecdef INTO v_fn_imm_secdef
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'guard_messages_classification_immutable';

  SELECT EXISTS (
    SELECT 1 FROM pg_trigger t
    JOIN pg_class c ON c.oid = t.tgrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relname = 'messages'
      AND t.tgname = 'trg_enforce_room_encryption_v2'
      AND (t.tgtype & 4) <> 0   -- INSERT
      AND (t.tgtype & 16) <> 0  -- UPDATE
  ) INTO v_trg_shape_ok;

  SELECT EXISTS (
    SELECT 1 FROM pg_trigger t
    JOIN pg_class c ON c.oid = t.tgrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relname = 'messages'
      AND t.tgname = 'trg_guard_messages_classification_immutable'
      AND (t.tgtype & 16) <> 0  -- UPDATE
  ) INTO v_trg_imm_ok;

  v_grant_shape_closed := NOT has_function_privilege('authenticated', 'public.enforce_room_encryption_v2()', 'EXECUTE')
                      AND NOT has_function_privilege('anon', 'public.enforce_room_encryption_v2()', 'EXECUTE');
  v_grant_imm_closed   := NOT has_function_privilege('authenticated', 'public.guard_messages_classification_immutable()', 'EXECUTE')
                      AND NOT has_function_privilege('anon', 'public.guard_messages_classification_immutable()', 'EXECUTE');

  INSERT INTO _probe_196_results VALUES (
    '01_prasyarat_fungsi_trigger_dan_grant',
    CASE WHEN COALESCE(v_fn_shape_secdef, FALSE)
          AND NOT COALESCE(v_fn_imm_secdef, TRUE)
          AND v_trg_shape_ok AND v_trg_imm_ok
          AND v_grant_shape_closed AND v_grant_imm_closed
         THEN 'PASS' ELSE 'FAIL' END,
    format('shape_sd=%s imm_sd=%s trg_shape=%s trg_imm=%s g1=%s g2=%s',
           v_fn_shape_secdef, v_fn_imm_secdef, v_trg_shape_ok, v_trg_imm_ok,
           v_grant_shape_closed, v_grant_imm_closed)
  );

  -- ── Fixture user & room ───────────────────────────────────────────────────
  INSERT INTO auth.users (id, email, aud, role, created_at, updated_at) VALUES
    (v_a, 'p196_a_' || v_a::TEXT || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_b, 'p196_b_' || v_b::TEXT || '@example.test', 'authenticated', 'authenticated', NOW(), NOW());

  INSERT INTO public.profiles (id, username, email, pin_hash, active_device_id, active_device_epoch) VALUES
    (v_a, 'p196_a_' || left(v_a::TEXT, 8), 'p196_a_' || v_a::TEXT || '@example.test', 'dummy_pin', 'dev-a', 1),
    (v_b, 'p196_b_' || left(v_b::TEXT, 8), 'p196_b_' || v_b::TEXT || '@example.test', 'dummy_pin', 'dev-b', 1)
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.chat_rooms (id, room_type, encryption_version, name, created_by) VALUES
    (v_room_normal,   'normal',   0, 'P196 Normal',   v_a),
    (v_room_guardian, 'guardian', 0, 'P196 Guardian', v_a),
    (v_room_group_v1, 'group',    1, 'P196 Grup V1',  v_a),
    (v_room_v2,       'normal',   2, 'P196 Room V2',  v_a);

  INSERT INTO public.room_participants (room_id, profile_id, role) VALUES
    (v_room_normal,   v_a, 'member'), (v_room_normal,   v_b, 'member'),
    (v_room_guardian, v_a, 'member'), (v_room_guardian, v_b, 'member'),
    (v_room_group_v1, v_a, 'owner'),  (v_room_group_v1, v_b, 'member'),
    (v_room_v2,       v_a, 'member'), (v_room_v2,       v_b, 'member');

  -- Beralih ke role authenticated sebagai user A
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_a::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  SET LOCAL ROLE authenticated;

  -- ── 02. Kontrol positif SKDM, grup v1 terenkripsi, room v2 ────────────────
  v_ok := 0;
  BEGIN
    INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, is_encrypted, encryption_version, is_control_event)
    VALUES
      (v_msg_skdm,     v_room_normal,   v_a, '{"v":1,"ct":"skdm"}', 'system', TRUE, 0, TRUE),
      (v_msg_normal,   v_room_normal,   v_a, '{"v":1,"ct":"norm"}', 'text',   TRUE, 0, FALSE),
      (v_msg_guardian, v_room_guardian, v_a, '{"v":1,"ct":"gdn"}',  'text',   TRUE, 0, FALSE),
      (v_msg_group_v1, v_room_group_v1, v_a, '{"v":1,"ct":"grp"}',  'text',   TRUE, 0, FALSE),
      (v_msg_v2,       v_room_v2,       v_a, '{"v":2,"ct":"v2"}',   'text',   TRUE, 2, FALSE);
    SELECT COUNT(*) INTO v_ok FROM public.messages
    WHERE id IN (v_msg_skdm, v_msg_normal, v_msg_guardian, v_msg_group_v1, v_msg_v2);
  EXCEPTION WHEN OTHERS THEN
    v_ok := -1;
  END;
  RESET ROLE;
  INSERT INTO _probe_196_results VALUES (
    '02_kontrol_positif_skdm_grup_v1_dan_room_v2',
    CASE WHEN v_ok = 5 THEN 'PASS' ELSE 'FAIL' END,
    format('inserted=%s', v_ok)
  );

  -- ── 03. system plaintext ditolak di normal, grup v1, room v2 ──────────────
  v_fail := 0;
  SET LOCAL ROLE authenticated;
  FOR i IN 1..3 LOOP
    BEGIN
      INSERT INTO public.messages (room_id, sender_id, content, msg_type, is_encrypted, encryption_version, is_control_event)
      VALUES (
        CASE i WHEN 1 THEN v_room_normal WHEN 2 THEN v_room_group_v1 ELSE v_room_v2 END,
        v_a, 'plaintext-sys', 'system', FALSE,
        CASE WHEN i = 3 THEN 2 ELSE 0 END,
        FALSE
      );
    EXCEPTION WHEN SQLSTATE '42501' THEN
      v_fail := v_fail + 1;
    END;
  END LOOP;
  RESET ROLE;
  INSERT INTO _probe_196_results VALUES (
    '03_system_plaintext_ditolak_di_normal_grup_v1_dan_v2',
    CASE WHEN v_fail = 3 THEN 'PASS' ELSE 'FAIL' END,
    format('rejected=%s/3', v_fail)
  );

  -- ── 04. is_control_event pada text atau plaintext ditolak ─────────────────
  v_fail := 0;
  SET LOCAL ROLE authenticated;
  BEGIN
    INSERT INTO public.messages (room_id, sender_id, content, msg_type, is_encrypted, is_control_event)
    VALUES (v_room_normal, v_a, '{"v":1}', 'text', TRUE, TRUE);
  EXCEPTION WHEN SQLSTATE '42501' THEN
    v_fail := v_fail + 1;
  END;
  BEGIN
    INSERT INTO public.messages (room_id, sender_id, content, msg_type, is_encrypted, is_control_event)
    VALUES (v_room_normal, v_a, 'plain', 'system', FALSE, TRUE);
  EXCEPTION WHEN SQLSTATE '42501' THEN
    v_fail := v_fail + 1;
  END;
  RESET ROLE;
  INSERT INTO _probe_196_results VALUES (
    '04_is_control_event_pada_text_atau_plaintext_ditolak',
    CASE WHEN v_fail = 2 THEN 'PASS' ELSE 'FAIL' END,
    format('rejected=%s/2', v_fail)
  );

  -- ── 05. plaintext grup v1 dan downgrade room v2 ditolak ───────────────────
  v_fail := 0;
  SET LOCAL ROLE authenticated;
  BEGIN
    INSERT INTO public.messages (room_id, sender_id, content, msg_type, is_encrypted, encryption_version)
    VALUES (v_room_group_v1, v_a, 'plain-grp', 'text', FALSE, 0);
  EXCEPTION WHEN SQLSTATE '42501' THEN
    v_fail := v_fail + 1;
  END;
  BEGIN
    INSERT INTO public.messages (room_id, sender_id, content, msg_type, is_encrypted, encryption_version)
    VALUES (v_room_v2, v_a, '{"v":1}', 'text', TRUE, 1);
  EXCEPTION WHEN SQLSTATE '42501' THEN
    v_fail := v_fail + 1;
  END;
  RESET ROLE;
  INSERT INTO _probe_196_results VALUES (
    '05_plaintext_grup_v1_dan_downgrade_room_v2_ditolak',
    CASE WHEN v_fail = 2 THEN 'PASS' ELSE 'FAIL' END,
    format('rejected=%s/2', v_fail)
  );

  -- ── 06. encryption_version=2 di room < 2 ditolak ──────────────────────────
  v_sqlstate := NULL;
  SET LOCAL ROLE authenticated;
  BEGIN
    INSERT INTO public.messages (room_id, sender_id, content, msg_type, is_encrypted, encryption_version)
    VALUES (v_room_normal, v_a, '{"v":2}', 'text', TRUE, 2);
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  RESET ROLE;
  INSERT INTO _probe_196_results VALUES (
    '06_encryption_version_2_di_room_non_v2_ditolak',
    CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s', v_sqlstate)
  );

  -- ── 07. tombstone bercontent ditolak, kosong diterima ─────────────────────
  v_sqlstate := NULL;
  v_ok := 0;
  SET LOCAL ROLE authenticated;
  BEGIN
    INSERT INTO public.messages (room_id, sender_id, content, msg_type, is_encrypted, is_deleted)
    VALUES (v_room_normal, v_a, 'bocor', 'text', FALSE, TRUE);
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  BEGIN
    INSERT INTO public.messages (id, room_id, sender_id, content, media_url, msg_type, is_encrypted, is_deleted)
    VALUES (v_msg_tomb_empty, v_room_normal, v_a, '', NULL, 'text', TRUE, TRUE);
    v_ok := 1;
  EXCEPTION WHEN OTHERS THEN
    v_ok := 0;
  END;
  RESET ROLE;
  INSERT INTO _probe_196_results VALUES (
    '07_tombstone_bercontent_ditolak_dan_kosong_diterima',
    CASE WHEN v_sqlstate = '42501' AND v_ok = 1 THEN 'PASS' ELSE 'FAIL' END,
    format('bercontent_sqlstate=%s kosong_ok=%s', v_sqlstate, v_ok)
  );

  -- ── 08. room tidak ditemukan ditolak (bukan fail-open) ────────────────────
  v_sqlstate := NULL;
  SET LOCAL ROLE authenticated;
  BEGIN
    INSERT INTO public.messages (room_id, sender_id, content, msg_type, is_encrypted)
    VALUES (v_room_missing, v_a, '{"v":1}', 'text', TRUE);
  EXCEPTION WHEN OTHERS THEN
    v_sqlstate := SQLSTATE;
  END;
  RESET ROLE;
  INSERT INTO _probe_196_results VALUES (
    '08_room_tidak_ditemukan_ditolak_bukan_fail_open',
    CASE WHEN v_sqlstate = '42501' THEN 'PASS' ELSE 'FAIL' END,
    format('sqlstate=%s', v_sqlstate)
  );

  -- ── 09. update authenticated ubah 7 kolom klasifikasi ditolak ─────────────
  SELECT created_at INTO v_created_before FROM public.messages WHERE id = v_msg_normal;
  v_fail := 0;
  SET LOCAL ROLE authenticated;
  BEGIN UPDATE public.messages SET room_id = v_room_group_v1 WHERE id = v_msg_normal; EXCEPTION WHEN SQLSTATE '42501' THEN v_fail := v_fail + 1; END;
  BEGIN UPDATE public.messages SET sender_id = v_b WHERE id = v_msg_normal; EXCEPTION WHEN SQLSTATE '42501' THEN v_fail := v_fail + 1; END;
  BEGIN UPDATE public.messages SET msg_type = 'system' WHERE id = v_msg_normal; EXCEPTION WHEN SQLSTATE '42501' THEN v_fail := v_fail + 1; END;
  BEGIN UPDATE public.messages SET is_encrypted = FALSE WHERE id = v_msg_normal; EXCEPTION WHEN SQLSTATE '42501' THEN v_fail := v_fail + 1; END;
  BEGIN UPDATE public.messages SET encryption_version = 2 WHERE id = v_msg_normal; EXCEPTION WHEN SQLSTATE '42501' THEN v_fail := v_fail + 1; END;
  BEGIN UPDATE public.messages SET is_control_event = TRUE WHERE id = v_msg_normal; EXCEPTION WHEN SQLSTATE '42501' THEN v_fail := v_fail + 1; END;
  BEGIN UPDATE public.messages SET created_at = NOW() - INTERVAL '1 day' WHERE id = v_msg_normal; EXCEPTION WHEN SQLSTATE '42501' THEN v_fail := v_fail + 1; END;
  RESET ROLE;
  SELECT room_id, sender_id, msg_type, is_encrypted, encryption_version, is_control_event, created_at
  INTO v_room_after, v_sender_after, v_msg_type_after, v_enc_after, v_ver_after, v_ctrl_after, v_created_after
  FROM public.messages WHERE id = v_msg_normal;

  INSERT INTO _probe_196_results VALUES (
    '09_update_authenticated_ubah_klasifikasi_ditolak_7_kolom',
    CASE WHEN v_fail = 7
          AND v_room_after = v_room_normal
          AND v_sender_after = v_a
          AND v_msg_type_after = 'text'
          AND v_enc_after = TRUE
          AND v_ver_after = 0
          AND v_ctrl_after = FALSE
          AND v_created_after = v_created_before
         THEN 'PASS' ELSE 'FAIL' END,
    format('rejected=%s/7 unchanged=%s', v_fail, (v_msg_type_after = 'text' AND v_enc_after AND NOT v_ctrl_after))
  );

  -- ── 10. update sah: edit, reaksi, scrub non-Guardian, Guardian soft-delete ─
  v_ok := 0;
  SET LOCAL ROLE authenticated;
  BEGIN
    UPDATE public.messages SET content = '{"v":1,"ct":"edited"}', edited_at = NOW() WHERE id = v_msg_normal;
    UPDATE public.messages SET reactions = '{"👍":["probe"]}'::jsonb WHERE id = v_msg_normal;
    UPDATE public.messages SET is_deleted = TRUE, content = '', media_url = NULL WHERE id = v_msg_normal;
    UPDATE public.messages SET is_deleted = TRUE WHERE id = v_msg_guardian;
    v_ok := 1;
  EXCEPTION WHEN OTHERS THEN
    v_ok := 0;
  END;
  RESET ROLE;
  INSERT INTO _probe_196_results VALUES (
    '10_update_sah_edit_reaksi_scrub_dan_guardian_soft_delete_diterima',
    CASE WHEN v_ok = 1 THEN 'PASS' ELSE 'FAIL' END,
    format('ok=%s', v_ok)
  );

  -- ── 11. legal hold tetap memblokir mutasi bukti ───────────────────────────
  PERFORM set_config('request.jwt.claims', '{"role":"service_role"}', TRUE);
  UPDATE public.profiles SET legal_hold_active = TRUE WHERE id = v_a;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_a::TEXT, 'role', 'authenticated')::TEXT, TRUE);
  v_sqlerrm := '';
  SET LOCAL ROLE authenticated;
  BEGIN
    UPDATE public.messages SET content = '{"v":1,"ct":"tamper"}' WHERE id = v_msg_v2;
  EXCEPTION WHEN OTHERS THEN
    v_sqlerrm := SQLERRM;
  END;
  RESET ROLE;
  INSERT INTO _probe_196_results VALUES (
    '11_legal_hold_tetap_memblokir_mutasi_bukti',
    CASE WHEN v_sqlerrm LIKE '%LEGAL_HOLD_BLOCKED%' THEN 'PASS' ELSE 'FAIL' END,
    format('err=%s', left(v_sqlerrm, 80))
  );
END $$;

SELECT * FROM _probe_196_results ORDER BY scenario;

ROLLBACK;
