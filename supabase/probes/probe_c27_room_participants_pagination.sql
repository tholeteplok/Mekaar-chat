-- ==============================================================================
-- probe_c27_room_participants_pagination.sql
-- Verifikasi server pendukung C27 (fetch scopes + probe sentinel pra-cutoff
-- terpaginasi): klien membaca room_participants/messages/hidden_messages per
-- halaman berurutan kunci dan hanya boleh menandai evaluasi retroaktif /
-- pembersihan manual selesai permanen sesudah SELURUH halaman terbaca dan
-- sentinel server terbukti kosong.
--
-- Probe ini memakai FIXTURE nyata di dalam transaksi (bukan data produksi
-- apa adanya): data kosong TIDAK menghasilkan PASS. Prasyarat yang tidak
-- terpenuhi menghasilkan baris FAIL berlabel, bukan PASS/skip.
--
-- Prasyarat:
--   - Migrasi sampai 206 sudah live (history_cleared_at + RPC
--     mark_room_history_cleared_at_cutoff SECURITY DEFINER).
--   - Minimal 2 profil di public.profiles untuk fixture.
--   - Dijalankan sebagai role pemilik/postgres (SQL Editor) sesi bersih.
--   - Seluruh mutasi fixture dibungkus BEGIN..ROLLBACK, tanpa efek permanen.
--
-- Hasil yang diharapkan: seluruh baris berstatus 'PASS'.
-- Catatan: kelengkapan paginasi klien sendiri dibuktikan tes Dart
-- fetchPaginatedRows (halaman pendek batas server, halaman dobel, tanpa
-- sesi); probe ini membuktikan prasyarat server + semantik query-nya.
-- ==============================================================================

BEGIN;

CREATE TEMP TABLE _probe_c27_results (
  scenario TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  detail TEXT
) ON COMMIT DROP;

DO $$
DECLARE
  v_missing TEXT;
  v_rpc_count BIGINT;
  v_rpc_secdef BOOLEAN;
  v_rls_off TEXT;
  v_policy_missing TEXT;
  v_pk_ok BOOLEAN;
  v_u1 UUID;
  v_u2 UUID;
  v_rooms UUID[] := ARRAY(
    SELECT gen_random_uuid() FROM generate_series(1, 7)
  );
  v_room_u2_only UUID := gen_random_uuid();
  v_cutoff TIMESTAMPTZ := clock_timestamp() - interval '1 hour';
  v_pre TIMESTAMPTZ;
  v_post TIMESTAMPTZ;
  v_msg_pre UUID[] := ARRAY(
    SELECT gen_random_uuid() FROM generate_series(1, 7)
  );
  v_msg_post UUID := gen_random_uuid();
  v_msg_u2_only UUID := gen_random_uuid();
  v_page_size CONSTANT INT := 3;
  v_offset INT;
  v_page_count BIGINT;
  v_paged_rooms UUID[] := '{}';
  v_sentinels UUID[];
  v_expected UUID[];
  v_visible_participants BIGINT;
  v_visible_messages BIGINT;
  v_visible_hidden BIGINT;
  v_anon_blocked BOOLEAN;
  i INT;
BEGIN
  v_pre := v_cutoff - interval '5 minutes';
  v_post := v_cutoff + interval '5 minutes';

  -- 01. Kolom yang dibaca klien ada.
  SELECT string_agg(want.tbl || '.' || want.col, ', ')
    INTO v_missing
  FROM (VALUES
    ('chat_rooms', 'id'),
    ('chat_rooms', 'room_type'),
    ('chat_rooms', 'encryption_version'),
    ('room_participants', 'room_id'),
    ('room_participants', 'profile_id'),
    ('room_participants', 'history_cleared_at'),
    ('messages', 'id'),
    ('messages', 'room_id'),
    ('messages', 'sender_id'),
    ('messages', 'is_encrypted'),
    ('messages', 'is_deleted'),
    ('messages', 'created_at'),
    ('hidden_messages', 'message_id'),
    ('hidden_messages', 'profile_id')
  ) AS want(tbl, col)
  WHERE NOT EXISTS (
    SELECT 1 FROM information_schema.columns c
    WHERE c.table_schema = 'public'
      AND c.table_name = want.tbl
      AND c.column_name = want.col
  );
  INSERT INTO _probe_c27_results VALUES (
    '01_kolom_probe_klien_ada',
    CASE WHEN v_missing IS NULL THEN 'PASS' ELSE 'FAIL' END,
    COALESCE('hilang: ' || v_missing, 'semua kolom ada')
  );

  -- 02. Prasyarat migrasi 206: RPC cutoff tepat satu, SECURITY DEFINER,
  -- anon ditolak EXECUTE, authenticated diizinkan.
  SELECT count(*), COALESCE(bool_and(p.prosecdef), FALSE)
    INTO v_rpc_count, v_rpc_secdef
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname = 'mark_room_history_cleared_at_cutoff';
  IF v_rpc_count <> 1 THEN
    INSERT INTO _probe_c27_results VALUES (
      '02_prasyarat_206_rpc_cutoff_secdef_privilege',
      'FAIL',
      'RPC mark_room_history_cleared_at_cutoff count=' || v_rpc_count
        || '; migrasi 206 belum live'
    );
  ELSE
    INSERT INTO _probe_c27_results VALUES (
      '02_prasyarat_206_rpc_cutoff_secdef_privilege',
      CASE
        WHEN v_rpc_secdef
         AND NOT has_function_privilege(
               'anon',
               'public.mark_room_history_cleared_at_cutoff(uuid, timestamptz)',
               'EXECUTE')
         AND has_function_privilege(
               'authenticated',
               'public.mark_room_history_cleared_at_cutoff(uuid, timestamptz)',
               'EXECUTE')
        THEN 'PASS' ELSE 'FAIL'
      END,
      'secdef=' || v_rpc_secdef::text
        || ',anon_execute=' || has_function_privilege(
             'anon',
             'public.mark_room_history_cleared_at_cutoff(uuid, timestamptz)',
             'EXECUTE')::text
        || ',authenticated_execute=' || has_function_privilege(
             'authenticated',
             'public.mark_room_history_cleared_at_cutoff(uuid, timestamptz)',
             'EXECUTE')::text
    );
  END IF;

  -- 03. RLS aktif + policy SELECT ada pada tabel yang dibaca probe klien.
  SELECT string_agg(c.relname, ', ') INTO v_rls_off
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relname IN (
      'chat_rooms', 'room_participants', 'messages', 'hidden_messages')
    AND NOT c.relrowsecurity;
  SELECT string_agg(want.tbl, ', ') INTO v_policy_missing
  FROM (VALUES
    ('chat_rooms'), ('room_participants'), ('messages'), ('hidden_messages')
  ) AS want(tbl)
  WHERE NOT EXISTS (
    SELECT 1 FROM pg_policies pol
    WHERE pol.schemaname = 'public'
      AND pol.tablename = want.tbl
      AND pol.cmd IN ('SELECT', 'ALL')
  );
  INSERT INTO _probe_c27_results VALUES (
    '03_rls_aktif_dan_policy_select_ada',
    CASE WHEN v_rls_off IS NULL AND v_policy_missing IS NULL
      THEN 'PASS' ELSE 'FAIL' END,
    'rls_mati=' || COALESCE(v_rls_off, '-')
      || ',policy_hilang=' || COALESCE(v_policy_missing, '-')
  );

  -- 04. PK (room_id, profile_id): urutan room_id per profil stabil.
  SELECT EXISTS (
    SELECT 1
    FROM pg_constraint con
    JOIN pg_class c ON c.oid = con.conrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND c.relname = 'room_participants'
      AND con.contype = 'p'
      AND (
        SELECT array_agg(a.attname ORDER BY k.ord)
        FROM unnest(con.conkey) WITH ORDINALITY AS k(attnum, ord)
        JOIN pg_attribute a
          ON a.attrelid = c.oid AND a.attnum = k.attnum
      ) = ARRAY['room_id', 'profile_id']::name[]
  ) INTO v_pk_ok;
  INSERT INTO _probe_c27_results VALUES (
    '04_pk_room_participants_stabil_paginasi',
    CASE WHEN v_pk_ok THEN 'PASS' ELSE 'FAIL' END,
    'pk(room_id,profile_id)=' || v_pk_ok::text
  );

  -- Fixture butuh 2 profil nyata; tanpa itu FAIL berlabel, bukan PASS.
  SELECT id INTO v_u1 FROM public.profiles ORDER BY id LIMIT 1;
  SELECT id INTO v_u2
  FROM public.profiles
  WHERE id <> v_u1
  ORDER BY id
  LIMIT 1;
  IF v_u1 IS NULL OR v_u2 IS NULL THEN
    INSERT INTO _probe_c27_results VALUES
      ('05_fixture_paginasi_peserta_lengkap', 'FAIL',
       'prasyarat: butuh minimal 2 profil untuk fixture'),
      ('06_fixture_sentinel_pra_cutoff_terdeteksi', 'FAIL',
       'prasyarat: butuh minimal 2 profil untuk fixture'),
      ('07_fixture_sesudah_hide_sentinel_kosong', 'FAIL',
       'prasyarat: butuh minimal 2 profil untuk fixture'),
      ('08_rls_authenticated_hanya_ruang_sendiri', 'FAIL',
       'prasyarat: butuh minimal 2 profil untuk fixture'),
      ('09_rls_anon_tidak_melihat_fixture', 'FAIL',
       'prasyarat: butuh minimal 2 profil untuk fixture');
    RETURN;
  END IF;

  -- Fixture: 7 room milik u1 (room ke-7 sudah ditandai cleared=cutoff),
  -- u2 ikut room ke-1, plus 1 room khusus u2.
  INSERT INTO public.chat_rooms (id, room_type, encryption_version)
  SELECT unnest(v_rooms), 'normal', 1;
  INSERT INTO public.chat_rooms (id, room_type, encryption_version)
  VALUES (v_room_u2_only, 'normal', 1);
  FOR i IN 1..7 LOOP
    INSERT INTO public.room_participants (room_id, profile_id, history_cleared_at)
    VALUES (
      v_rooms[i],
      v_u1,
      CASE WHEN i = 7 THEN v_cutoff ELSE NULL END
    );
  END LOOP;
  INSERT INTO public.room_participants (room_id, profile_id, history_cleared_at)
  VALUES
    (v_rooms[1], v_u2, NULL),
    (v_room_u2_only, v_u2, NULL);

  -- Pesan pra-cutoff terenkripsi di tiap room u1; variasi pengecualian:
  -- room1 disembunyikan untuk u1, room3 plaintext, room4 terhapus,
  -- room7 room-nya sudah cleared. Sentinel sejati: room2, room5, room6.
  FOR i IN 1..7 LOOP
    INSERT INTO public.messages (
      id, room_id, sender_id, content, msg_type,
      is_encrypted, is_deleted, created_at)
    VALUES (
      v_msg_pre[i], v_rooms[i], v_u2, 'fixture-pre', 'text',
      i <> 3, i = 4, v_pre);
  END LOOP;
  INSERT INTO public.messages (
    id, room_id, sender_id, content, msg_type,
    is_encrypted, is_deleted, created_at)
  VALUES
    (v_msg_post, v_rooms[2], v_u2, 'fixture-post', 'text',
     TRUE, FALSE, v_post),
    (v_msg_u2_only, v_room_u2_only, v_u2, 'fixture-u2-only', 'text',
     TRUE, FALSE, v_pre);
  INSERT INTO public.hidden_messages (profile_id, message_id)
  VALUES (v_u1, v_msg_pre[1]), (v_u2, v_msg_pre[1]);

  -- 05. Paginasi peserta u1 ukuran halaman 3 (lebih kecil dari total 7),
  -- offset maju sebesar baris kembali, berhenti hanya pada halaman kosong
  -- — persis semantik fetchPaginatedRows klien.
  v_offset := 0;
  LOOP
    SELECT count(*) INTO v_page_count
    FROM (
      SELECT room_id
      FROM public.room_participants
      WHERE profile_id = v_u1
        AND room_id = ANY (v_rooms)
      ORDER BY room_id
      LIMIT v_page_size OFFSET v_offset
    ) page_rows;
    EXIT WHEN v_page_count = 0;
    v_paged_rooms := v_paged_rooms || ARRAY(
      SELECT room_id
      FROM public.room_participants
      WHERE profile_id = v_u1
        AND room_id = ANY (v_rooms)
      ORDER BY room_id
      LIMIT v_page_size OFFSET v_offset
    );
    v_offset := v_offset + v_page_count::int;
  END LOOP;
  INSERT INTO _probe_c27_results VALUES (
    '05_fixture_paginasi_peserta_lengkap',
    CASE
      WHEN cardinality(v_paged_rooms) = 7
       AND v_paged_rooms @> v_rooms
       AND v_rooms @> v_paged_rooms
      THEN 'PASS' ELSE 'FAIL'
    END,
    'terpaginasi=' || cardinality(v_paged_rooms) || ' dari 7 fixture'
  );

  -- 06. Semantik probe sentinel klien atas fixture.
  SELECT COALESCE(array_agg(m.id ORDER BY m.id), '{}')
    INTO v_sentinels
  FROM public.messages m
  JOIN public.room_participants rp
    ON rp.room_id = m.room_id AND rp.profile_id = v_u1
  WHERE m.room_id = ANY (v_rooms)
    AND (rp.history_cleared_at IS NULL OR rp.history_cleared_at < v_cutoff)
    AND m.is_encrypted = TRUE
    AND m.is_deleted = FALSE
    AND m.created_at <= v_cutoff
    AND NOT EXISTS (
      SELECT 1 FROM public.hidden_messages h
      WHERE h.profile_id = v_u1 AND h.message_id = m.id
    );
  v_expected := ARRAY[v_msg_pre[2], v_msg_pre[5], v_msg_pre[6]];
  SELECT array_agg(x ORDER BY x) INTO v_expected FROM unnest(v_expected) x;
  INSERT INTO _probe_c27_results VALUES (
    '06_fixture_sentinel_pra_cutoff_terdeteksi',
    CASE WHEN v_sentinels = v_expected THEN 'PASS' ELSE 'FAIL' END,
    'sentinel=' || cardinality(v_sentinels)
      || ' diharapkan=3 (hidden/plaintext/terhapus/cleared/pasca-cutoff '
      || 'terkecuali)'
  );

  -- 07. Sesudah seluruh sentinel disembunyikan untuk u1: probe kosong.
  INSERT INTO public.hidden_messages (profile_id, message_id)
  SELECT v_u1, unnest(v_expected)
  ON CONFLICT DO NOTHING;
  SELECT count(*) INTO v_page_count
  FROM public.messages m
  JOIN public.room_participants rp
    ON rp.room_id = m.room_id AND rp.profile_id = v_u1
  WHERE m.room_id = ANY (v_rooms)
    AND (rp.history_cleared_at IS NULL OR rp.history_cleared_at < v_cutoff)
    AND m.is_encrypted = TRUE
    AND m.is_deleted = FALSE
    AND m.created_at <= v_cutoff
    AND NOT EXISTS (
      SELECT 1 FROM public.hidden_messages h
      WHERE h.profile_id = v_u1 AND h.message_id = m.id
    );
  INSERT INTO _probe_c27_results VALUES (
    '07_fixture_sesudah_hide_sentinel_kosong',
    CASE WHEN v_page_count = 0 THEN 'PASS' ELSE 'FAIL' END,
    'sisa_sentinel=' || v_page_count
  );

  -- 08. RLS authenticated sebagai u1: hanya peserta/pesan room sendiri,
  -- hidden hanya milik sendiri; room khusus u2 tidak terlihat.
  PERFORM set_config('request.jwt.claim.sub', v_u1::text, TRUE);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', TRUE);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    SELECT count(*) INTO v_visible_participants
    FROM public.room_participants
    WHERE room_id = ANY (v_rooms || v_room_u2_only);
    SELECT count(*) INTO v_visible_messages
    FROM public.messages
    WHERE room_id = ANY (v_rooms || v_room_u2_only);
    SELECT count(*) INTO v_visible_hidden
    FROM public.hidden_messages
    WHERE message_id = ANY (v_msg_pre);
  EXCEPTION WHEN OTHERS THEN
    v_visible_participants := -1;
    v_visible_messages := -1;
    v_visible_hidden := -1;
  END;
  EXECUTE 'RESET ROLE';
  -- Peserta terlihat: 7 milik u1 + u2 di room1 = 8. Pesan terlihat:
  -- 7 pra + 1 pasca di room u1 = 8. Hidden terlihat: room1 + 3 sentinel
  -- yang baru disembunyikan untuk u1 = 4 (milik u2 tidak ikut).
  INSERT INTO _probe_c27_results VALUES (
    '08_rls_authenticated_hanya_ruang_sendiri',
    CASE
      WHEN v_visible_participants = 8
       AND v_visible_messages = 8
       AND v_visible_hidden = 4
      THEN 'PASS' ELSE 'FAIL'
    END,
    'peserta=' || v_visible_participants || '/8'
      || ',pesan=' || v_visible_messages || '/8'
      || ',hidden=' || v_visible_hidden || '/4'
  );

  -- 09. RLS anon: fixture tidak terlihat / akses ditolak.
  PERFORM set_config('request.jwt.claim.sub', '', TRUE);
  PERFORM set_config('request.jwt.claim.role', 'anon', TRUE);
  EXECUTE 'SET LOCAL ROLE anon';
  BEGIN
    SELECT count(*) INTO v_visible_participants
    FROM public.room_participants
    WHERE room_id = ANY (v_rooms || v_room_u2_only);
    v_anon_blocked := v_visible_participants = 0;
  EXCEPTION WHEN OTHERS THEN
    v_anon_blocked := TRUE;
  END;
  EXECUTE 'RESET ROLE';
  PERFORM set_config('request.jwt.claim.sub', '', TRUE);
  PERFORM set_config('request.jwt.claim.role', 'service_role', TRUE);
  INSERT INTO _probe_c27_results VALUES (
    '09_rls_anon_tidak_melihat_fixture',
    CASE WHEN v_anon_blocked THEN 'PASS' ELSE 'FAIL' END,
    CASE WHEN v_anon_blocked THEN 'anon melihat 0 / ditolak'
         ELSE 'anon melihat fixture' END
  );
END $$;

SELECT scenario, status, detail
FROM _probe_c27_results
ORDER BY scenario;

ROLLBACK;
