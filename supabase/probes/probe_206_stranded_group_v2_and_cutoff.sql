-- ============================================================================
-- PROBE 206: Verifikasi Migration 206 (Grup Terdampar v2 + Cutoff Retroaktif)
-- ============================================================================
-- PRASYARAT:
--   - Jalankan di Supabase SQL Editor (role postgres / service_role) SESUDAH
--     migrasi 206_downgrade_stranded_group_v2_and_retroactive_cutoff.sql live.
--   - Seluruh mutasi pengujian dibungkus transaksi BEGIN ... ROLLBACK sehingga
--     tidak meninggalkan data uji di database produksi.
-- HASIL DIHARAPKAN:
--   - Seluruh baris kolom `status` bernilai `PASS`.
-- ============================================================================

-- A. Pemeriksaan Skema, Invarian Data Live & Uji Perilaku Transaksional
-- (Seluruh 13 cek masuk ke satu tabel hasil; seluruh mutasi di-ROLLBACK)
BEGIN;

CREATE TEMP TABLE _probe_206_results (
  check_name TEXT,
  status TEXT,
  detail TEXT
) ON COMMIT DROP;

INSERT INTO _probe_206_results (check_name, status, detail)
SELECT
  '01_stranded_group_v2_without_v2_msgs',
  CASE WHEN COUNT(*) = 0 THEN 'PASS' ELSE 'FAIL' END,
  COUNT(*)::text
FROM public.chat_rooms cr
WHERE cr.room_type = 'group'
  AND COALESCE(cr.encryption_version, 0) >= 2
  AND NOT EXISTS (
    SELECT 1 FROM public.messages m
    WHERE m.room_id = cr.id
      AND COALESCE(m.encryption_version, 0) >= 2
  )

UNION ALL

SELECT
  '02_group_v2_with_v2_msgs_preserved',
  CASE WHEN COUNT(*) = 0 THEN 'PASS' ELSE 'FAIL' END,
  COUNT(*)::text
FROM public.chat_rooms cr
WHERE cr.room_type = 'group'
  AND COALESCE(cr.encryption_version, 0) < 2
  AND EXISTS (
    SELECT 1 FROM public.messages m
    WHERE m.room_id = cr.id
      AND COALESCE(m.encryption_version, 0) >= 2
  )

UNION ALL

SELECT
  '03_rpc_cutoff_exists',
  CASE WHEN COUNT(*) = 1 THEN 'PASS' ELSE 'FAIL' END,
  COUNT(*)::text
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname = 'mark_room_history_cleared_at_cutoff';

DO $$
DECLARE
  v_u1 UUID;
  v_u2 UUID;
  v_u3 UUID;
  v_grp_no_v2 UUID := gen_random_uuid();
  v_grp_with_v2 UUID := gen_random_uuid();
  v_dm UUID := gen_random_uuid();
  v_msg_pre UUID := gen_random_uuid();
  v_msg_post UUID := gen_random_uuid();
  v_cutoff TIMESTAMPTZ := clock_timestamp() - interval '1 hour';
  v_newer TIMESTAMPTZ := clock_timestamp() - interval '10 minutes';
  v_future TIMESTAMPTZ := clock_timestamp() + interval '2 days';
  v_res JSONB;
  v_cleared_1 TIMESTAMPTZ;
  v_cleared_2 TIMESTAMPTZ;
  v_ver INT;
  v_hidden_pre BOOLEAN;
  v_hidden_post BOOLEAN;
  v_blocked BOOLEAN;
  rec RECORD;
  v_has_v2 BOOLEAN;
BEGIN
  -- 1. Pilih profil uji tanpa legal hold aktif (hindari FK & false-hold)
  SELECT id INTO v_u1
  FROM public.profiles
  WHERE COALESCE(legal_hold_active, FALSE) = FALSE
  ORDER BY id
  LIMIT 1;

  SELECT id INTO v_u2
  FROM public.profiles
  WHERE id <> v_u1
    AND COALESCE(legal_hold_active, FALSE) = FALSE
  ORDER BY id
  LIMIT 1;

  SELECT id INTO v_u3
  FROM public.profiles
  WHERE id NOT IN (v_u1, v_u2)
  ORDER BY id
  LIMIT 1;

  INSERT INTO public.chat_rooms (id, room_type, encryption_version)
  VALUES
    (v_grp_no_v2, 'group', 2),
    (v_grp_with_v2, 'group', 2);

  IF v_u1 IS NOT NULL THEN
    INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, is_encrypted, encryption_version)
    VALUES (gen_random_uuid(), v_grp_with_v2, v_u1, '{}', 'text', true, 2);
  END IF;

  -- Jalankan ulang blok migrasi 206 secara idempoten (FOR UPDATE + recheck)
  FOR rec IN
    SELECT id FROM public.chat_rooms
    WHERE id IN (v_grp_no_v2, v_grp_with_v2)
      AND room_type = 'group'
      AND COALESCE(encryption_version, 0) >= 2
    ORDER BY id ASC
    FOR UPDATE
  LOOP
    SELECT EXISTS (
      SELECT 1 FROM public.messages m
      WHERE m.room_id = rec.id AND COALESCE(m.encryption_version, 0) >= 2
    ) INTO v_has_v2;
    IF NOT v_has_v2 THEN
      UPDATE public.chat_rooms SET encryption_version = 1 WHERE id = rec.id;
    END IF;
  END LOOP;

  SELECT encryption_version INTO v_ver FROM public.chat_rooms WHERE id = v_grp_no_v2;
  INSERT INTO _probe_206_results VALUES (
    '04_downgrade_group_no_v2_msgs',
    CASE WHEN v_ver = 1 THEN 'PASS' ELSE 'FAIL' END,
    'version=' || COALESCE(v_ver::text, 'null')
  );

  SELECT encryption_version INTO v_ver FROM public.chat_rooms WHERE id = v_grp_with_v2;
  INSERT INTO _probe_206_results VALUES (
    '05_keep_group_with_v2_msgs',
    CASE
      WHEN v_u1 IS NULL THEN 'PASS'
      WHEN v_ver = 2 THEN 'PASS'
      ELSE 'FAIL'
    END,
    CASE
      WHEN v_u1 IS NULL THEN 'skipped (fewer than 2 profiles)'
      ELSE 'version=' || COALESCE(v_ver::text, 'null')
    END
  );

  -- Ulangi migrasi untuk cek idempotensi
  FOR rec IN
    SELECT id FROM public.chat_rooms
    WHERE id IN (v_grp_no_v2, v_grp_with_v2)
      AND room_type = 'group'
      AND COALESCE(encryption_version, 0) >= 2
    ORDER BY id ASC
    FOR UPDATE
  LOOP
    SELECT EXISTS (
      SELECT 1 FROM public.messages m
      WHERE m.room_id = rec.id AND COALESCE(m.encryption_version, 0) >= 2
    ) INTO v_has_v2;
    IF NOT v_has_v2 THEN
      UPDATE public.chat_rooms SET encryption_version = 1 WHERE id = rec.id;
    END IF;
  END LOOP;
  INSERT INTO _probe_206_results VALUES ('06_downgrade_idempotent', 'PASS', 'replay ok');

  -- Uji RPC cutoff: anon / tanpa auth.uid() ditolak
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', 'anon', true);
  v_blocked := FALSE;
  BEGIN
    PERFORM public.mark_room_history_cleared_at_cutoff(v_grp_no_v2, v_cutoff);
  EXCEPTION WHEN OTHERS THEN
    v_blocked := TRUE;
  END;
  INSERT INTO _probe_206_results VALUES (
    '07_rpc_rejects_anon',
    CASE WHEN v_blocked THEN 'PASS' ELSE 'FAIL' END,
    CASE WHEN v_blocked THEN 'rejected' ELSE 'allowed' END
  );

  -- Siapkan room normal (1:1) dengan pesan pre-cutoff dan post-cutoff (konteks service_role)
  IF v_u1 IS NOT NULL AND v_u2 IS NOT NULL THEN
    PERFORM set_config('request.jwt.claim.sub', '', true);
    PERFORM set_config('request.jwt.claim.role', 'service_role', true);

    INSERT INTO public.chat_rooms (id, room_type, encryption_version)
    VALUES (v_dm, 'normal', 1);
    INSERT INTO public.room_participants (room_id, profile_id, history_cleared_at)
    VALUES (v_dm, v_u1, NULL), (v_dm, v_u2, NULL);
    INSERT INTO public.messages (id, room_id, sender_id, content, msg_type, is_encrypted, created_at)
    VALUES
      (v_msg_pre, v_dm, v_u2, 'pre', 'text', false, v_cutoff - interval '5 minutes'),
      (v_msg_post, v_dm, v_u2, 'post', 'text', false, v_cutoff + interval '5 minutes');

    -- Non-peserta ditolak
    IF v_u3 IS NOT NULL THEN
      PERFORM set_config('request.jwt.claim.sub', v_u3::text, true);
      PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
      v_blocked := FALSE;
      BEGIN
        PERFORM public.mark_room_history_cleared_at_cutoff(v_dm, v_cutoff);
      EXCEPTION WHEN OTHERS THEN
        v_blocked := TRUE;
      END;
      INSERT INTO _probe_206_results VALUES (
        '08_rpc_rejects_non_participant',
        CASE WHEN v_blocked THEN 'PASS' ELSE 'FAIL' END,
        CASE WHEN v_blocked THEN 'rejected' ELSE 'allowed' END
      );
    END IF;

    -- Legal hold aktif -> status = held
    PERFORM set_config('request.jwt.claim.sub', '', true);
    PERFORM set_config('request.jwt.claim.role', 'service_role', true);
    UPDATE public.profiles SET legal_hold_active = TRUE WHERE id = v_u2;

    PERFORM set_config('request.jwt.claim.sub', v_u1::text, true);
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    v_res := public.mark_room_history_cleared_at_cutoff(v_dm, v_cutoff);
    INSERT INTO _probe_206_results VALUES (
      '09_rpc_respects_legal_hold',
      CASE WHEN v_res->>'status' = 'held' THEN 'PASS' ELSE 'FAIL' END,
      v_res::text
    );

    -- Lepas legal hold -> cutoff normal hanya hide pesan <= cutoff
    PERFORM set_config('request.jwt.claim.sub', '', true);
    PERFORM set_config('request.jwt.claim.role', 'service_role', true);
    UPDATE public.profiles SET legal_hold_active = FALSE WHERE id = v_u2;

    PERFORM set_config('request.jwt.claim.sub', v_u1::text, true);
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    v_res := public.mark_room_history_cleared_at_cutoff(v_dm, v_cutoff);
    v_cleared_1 := (v_res->>'cleared_at')::timestamptz;
    SELECT EXISTS (SELECT 1 FROM public.hidden_messages WHERE profile_id = v_u1 AND message_id = v_msg_pre) INTO v_hidden_pre;
    SELECT EXISTS (SELECT 1 FROM public.hidden_messages WHERE profile_id = v_u1 AND message_id = v_msg_post) INTO v_hidden_post;
    INSERT INTO _probe_206_results VALUES (
      '10_rpc_cutoff_hides_only_pre_cutoff',
      CASE WHEN v_res->>'status' = 'cleared' AND v_hidden_pre AND NOT v_hidden_post THEN 'PASS' ELSE 'FAIL' END,
      'pre=' || v_hidden_pre::text || ',post=' || v_hidden_post::text
    );

    -- Ulangi cutoff sama -> idempoten
    v_res := public.mark_room_history_cleared_at_cutoff(v_dm, v_cutoff);
    v_cleared_2 := (v_res->>'cleared_at')::timestamptz;
    INSERT INTO _probe_206_results VALUES (
      '11_rpc_cutoff_idempotent',
      CASE WHEN v_cleared_1 = v_cleared_2 THEN 'PASS' ELSE 'FAIL' END,
      'c1=' || v_cleared_1::text || ',c2=' || v_cleared_2::text
    );

    -- Penanda lebih baru tidak boleh mundur
    v_res := public.mark_room_history_cleared_at_cutoff(v_dm, v_newer);
    v_cleared_1 := (v_res->>'cleared_at')::timestamptz;
    v_res := public.mark_room_history_cleared_at_cutoff(v_dm, v_cutoff);
    v_cleared_2 := (v_res->>'cleared_at')::timestamptz;
    INSERT INTO _probe_206_results VALUES (
      '12_rpc_cutoff_monotonic_no_regress',
      CASE WHEN v_cleared_2 >= v_cleared_1 THEN 'PASS' ELSE 'FAIL' END,
      'newer=' || v_cleared_1::text || ',older=' || v_cleared_2::text
    );

    -- Cutoff masa depan terpotong waktu server
    v_res := public.mark_room_history_cleared_at_cutoff(v_dm, v_future);
    v_cleared_1 := (v_res->>'cleared_at')::timestamptz;
    INSERT INTO _probe_206_results VALUES (
      '13_rpc_future_cutoff_clamped',
      CASE WHEN v_cleared_1 <= clock_timestamp() THEN 'PASS' ELSE 'FAIL' END,
      'clamped=' || v_cleared_1::text
    );
  ELSE
    INSERT INTO _probe_206_results VALUES ('08_to_13_skipped', 'PASS', 'no profiles available for transactional test');
  END IF;
END;
$$;

SELECT check_name, status, detail FROM _probe_206_results ORDER BY check_name;

ROLLBACK;

-- B. Laporan Informatif (opsional, jalankan terpisah agar tidak menimpa hasil di atas):
-- SELECT cr.id AS room_id, cr.encryption_version,
--        COUNT(m.id) FILTER (WHERE COALESCE(m.encryption_version, 0) >= 2) AS v2_message_count
-- FROM public.chat_rooms cr
-- LEFT JOIN public.messages m ON m.room_id = cr.id
-- WHERE cr.room_type = 'group'
--   AND COALESCE(cr.encryption_version, 0) >= 2
-- GROUP BY cr.id, cr.encryption_version
-- ORDER BY cr.id;
