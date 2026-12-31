-- ==============================================================================
-- probe_201_inbox_avatar.sql
-- Verifikasi rollback-safe untuk migrasi
--   201_fix_inbox_counterpart_avatar_fallback.sql
--
-- Prasyarat:
--   - Migrasi 01..201 sudah diterapkan (live) di proyek Supabase target melalui
--     Supabase CLI, dan riwayat migrasi 199/200 sudah lurus.
--   - Dijalankan sebagai role pemilik/postgres pada sesi bersih (tanpa transaksi
--     terbuka lain).
--
-- Hasil yang diharapkan:
--   - Tepat 6 baris scenario pada output akhir, seluruhnya status = 'PASS'.
--   - Seluruh mutasi fixture di-rollback otomatis (ROLLBACK di akhir berkas).
-- ==============================================================================

BEGIN;

CREATE TEMP TABLE _probe_201_results (
  scenario TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  detail TEXT
) ON COMMIT DROP;

DO $$
DECLARE
  v_viewer UUID := gen_random_uuid();
  v_peer_no_photo UUID := gen_random_uuid();
  v_peer_with_photo UUID := gen_random_uuid();
  v_peer_blank UUID := gen_random_uuid();

  v_room_no_photo UUID := gen_random_uuid();
  v_room_with_photo UUID := gen_random_uuid();
  v_room_self UUID := gen_random_uuid();
  v_room_group_no_photo UUID := gen_random_uuid();
  v_room_blank_peer UUID := gen_random_uuid();

  v_inbox JSONB := '[]'::jsonb;
  v_elem_no_photo JSONB;
  v_elem_with_photo JSONB;
  v_elem_self JSONB;
  v_elem_group JSONB;
  v_elem_blank JSONB;

  v_fn_oid OID;
  v_anon_exec BOOLEAN := TRUE;
  v_public_exec BOOLEAN := TRUE;
  v_auth_exec BOOLEAN := FALSE;

  v_s1_ok BOOLEAN := FALSE;
  v_s2_ok BOOLEAN := FALSE;
  v_s3_ok BOOLEAN := FALSE;
  v_s4_ok BOOLEAN := FALSE;
  v_s5_ok BOOLEAN := FALSE;
  v_s6_ok BOOLEAN := FALSE;
BEGIN
  -- ── Fixture pengguna & profil (penonton berfoto) ────────────────────────────
  INSERT INTO auth.users (id, email, aud, role, created_at, updated_at) VALUES
    (v_viewer,          'p201_v_' || v_viewer::text          || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_peer_no_photo,   'p201_n_' || v_peer_no_photo::text   || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_peer_with_photo, 'p201_p_' || v_peer_with_photo::text || '@example.test', 'authenticated', 'authenticated', NOW(), NOW()),
    (v_peer_blank,      'p201_b_' || v_peer_blank::text      || '@example.test', 'authenticated', 'authenticated', NOW(), NOW());

  INSERT INTO public.profiles (id, username, email, pin_hash, is_suspended) VALUES
    (v_viewer,          'p201v' || left(replace(v_viewer::text, '-', ''), 8),          'p201_v_' || v_viewer::text          || '@example.test', 'pin', FALSE),
    (v_peer_no_photo,   'p201n' || left(replace(v_peer_no_photo::text, '-', ''), 8),   'p201_n_' || v_peer_no_photo::text   || '@example.test', 'pin', FALSE),
    (v_peer_with_photo, 'p201p' || left(replace(v_peer_with_photo::text, '-', ''), 8), 'p201_p_' || v_peer_with_photo::text || '@example.test', 'pin', FALSE),
    (v_peer_blank,      'p201b' || left(replace(v_peer_blank::text, '-', ''), 8),      'p201_b_' || v_peer_blank::text      || '@example.test', 'pin', FALSE)
  ON CONFLICT (id) DO NOTHING;

  -- Eksplisit UPDATE karena trigger handle_new_user() dapat sudah menyisipkan baris profiles
  UPDATE public.profiles
  SET username     = 'p201v' || left(replace(v_viewer::text, '-', ''), 8),
      display_name = 'Penonton Utama',
      full_name    = 'Penonton Lengkap',
      avatar_url   = 'https://cdn.example.test/viewer.jpg',
      is_suspended = FALSE
  WHERE id = v_viewer;

  UPDATE public.profiles
  SET username     = 'p201n' || left(replace(v_peer_no_photo::text, '-', ''), 8),
      display_name = 'Budi Tanpa Foto',
      full_name    = 'Budi Santoso',
      avatar_url   = NULL,
      is_suspended = FALSE
  WHERE id = v_peer_no_photo;

  UPDATE public.profiles
  SET username     = 'p201p' || left(replace(v_peer_with_photo::text, '-', ''), 8),
      display_name = 'Siti Berfoto',
      full_name    = 'Siti Aminah',
      avatar_url   = 'https://cdn.example.test/peer-siti.jpg',
      is_suspended = FALSE
  WHERE id = v_peer_with_photo;

  UPDATE public.profiles
  SET username     = '',
      display_name = NULL,
      full_name    = NULL,
      avatar_url   = NULL,
      is_suspended = FALSE
  WHERE id = v_peer_blank;

  -- ── Fixture room & peserta ──────────────────────────────────────────────────
  INSERT INTO public.chat_rooms (id, room_type, name, avatar_url, created_by, encryption_version, group_epoch) VALUES
    (v_room_no_photo,       'normal', 'Room No Photo',   NULL, v_viewer, 0, 1),
    (v_room_with_photo,     'normal', 'Room With Photo', NULL, v_viewer, 0, 1),
    (v_room_self,           'normal', 'Room Self',       NULL, v_viewer, 0, 1),
    (v_room_group_no_photo, 'group',  'Grup Tanpa Foto', NULL, v_viewer, 0, 1),
    (v_room_blank_peer,     'normal', 'Room Blank Peer', NULL, v_viewer, 0, 1);

  INSERT INTO public.room_participants (room_id, profile_id, role, deleted_at) VALUES
    (v_room_no_photo,       v_viewer,          'member', NULL),
    (v_room_no_photo,       v_peer_no_photo,   'member', NULL),
    (v_room_with_photo,     v_viewer,          'member', NULL),
    (v_room_with_photo,     v_peer_with_photo, 'member', NULL),
    (v_room_self,           v_viewer,          'member', NULL),
    (v_room_group_no_photo, v_viewer,          'owner',  NULL),
    (v_room_group_no_photo, v_peer_no_photo,   'member', NULL),
    (v_room_blank_peer,     v_viewer,          'member', NULL),
    (v_room_blank_peer,     v_peer_blank,      'member', NULL);

  -- ── Eksekusi nyata get_user_inbox() sebagai authenticated viewer ────────────
  PERFORM set_config(
    'request.jwt.claims',
    json_build_object('sub', v_viewer, 'role', 'authenticated')::text,
    TRUE
  );
  SET LOCAL ROLE authenticated;
  SELECT public.get_user_inbox() INTO v_inbox;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '{}', TRUE);

  SELECT elem INTO v_elem_no_photo
  FROM jsonb_array_elements(v_inbox) AS elem
  WHERE elem->>'id' = v_room_no_photo::text;

  SELECT elem INTO v_elem_with_photo
  FROM jsonb_array_elements(v_inbox) AS elem
  WHERE elem->>'id' = v_room_with_photo::text;

  SELECT elem INTO v_elem_self
  FROM jsonb_array_elements(v_inbox) AS elem
  WHERE elem->>'id' = v_room_self::text;

  SELECT elem INTO v_elem_group
  FROM jsonb_array_elements(v_inbox) AS elem
  WHERE elem->>'id' = v_room_group_no_photo::text;

  SELECT elem INTO v_elem_blank
  FROM jsonb_array_elements(v_inbox) AS elem
  WHERE elem->>'id' = v_room_blank_peer::text;

  -- ── 01. Lawan tanpa foto -> avatarUrl NULL, bukan foto penonton ─────────────
  v_s1_ok := (
    v_elem_no_photo IS NOT NULL
    AND jsonb_typeof(v_elem_no_photo->'avatarUrl') = 'null'
    AND v_elem_no_photo->>'name' = 'Budi Tanpa Foto'
    AND v_elem_no_photo->>'avatar' = 'B'
    AND v_elem_no_photo->>'otherUserId' = v_peer_no_photo::text
  );
  INSERT INTO _probe_201_results VALUES (
    '01_lawan_tanpa_foto_avatar_null_bukan_foto_penonton',
    CASE WHEN v_s1_ok THEN 'PASS' ELSE 'FAIL' END,
    format(
      'avatarType=%s name=%s avatar=%s other=%s',
      jsonb_typeof(v_elem_no_photo->'avatarUrl'),
      v_elem_no_photo->>'name',
      v_elem_no_photo->>'avatar',
      v_elem_no_photo->>'otherUserId'
    )
  );

  -- ── 02. Lawan berfoto -> tampil foto lawan ──────────────────────────────────
  v_s2_ok := (
    v_elem_with_photo IS NOT NULL
    AND v_elem_with_photo->>'avatarUrl' = 'https://cdn.example.test/peer-siti.jpg'
    AND v_elem_with_photo->>'name' = 'Siti Berfoto'
    AND v_elem_with_photo->>'avatar' = 'S'
  );
  INSERT INTO _probe_201_results VALUES (
    '02_lawan_berfoto_tampil_foto_lawan',
    CASE WHEN v_s2_ok THEN 'PASS' ELSE 'FAIL' END,
    format(
      'avatarUrl=%s name=%s avatar=%s',
      v_elem_with_photo->>'avatarUrl',
      v_elem_with_photo->>'name',
      v_elem_with_photo->>'avatar'
    )
  );

  -- ── 03. Room mandiri tanpa lawan -> foto & nama penonton sendiri ────────────
  v_s3_ok := (
    v_elem_self IS NOT NULL
    AND v_elem_self->>'avatarUrl' = 'https://cdn.example.test/viewer.jpg'
    AND v_elem_self->>'name' = 'Penonton Utama'
    AND v_elem_self->>'avatar' = 'P'
    AND v_elem_self->>'otherUserId' = v_viewer::text
  );
  INSERT INTO _probe_201_results VALUES (
    '03_room_mandiri_tanpa_lawan_foto_dan_nama_penonton',
    CASE WHEN v_s3_ok THEN 'PASS' ELSE 'FAIL' END,
    format(
      'avatarUrl=%s name=%s avatar=%s other=%s',
      v_elem_self->>'avatarUrl',
      v_elem_self->>'name',
      v_elem_self->>'avatar',
      v_elem_self->>'otherUserId'
    )
  );

  -- ── 04. Grup tanpa foto -> avatarUrl NULL ───────────────────────────────────
  v_s4_ok := (
    v_elem_group IS NOT NULL
    AND jsonb_typeof(v_elem_group->'avatarUrl') = 'null'
    AND (v_elem_group->>'isGroup')::boolean = TRUE
    AND v_elem_group->>'name' = 'Grup Tanpa Foto'
    AND v_elem_group->>'avatar' = 'G'
  );
  INSERT INTO _probe_201_results VALUES (
    '04_grup_tanpa_foto_avatar_null',
    CASE WHEN v_s4_ok THEN 'PASS' ELSE 'FAIL' END,
    format(
      'avatarType=%s isGroup=%s name=%s avatar=%s',
      jsonb_typeof(v_elem_group->'avatarUrl'),
      v_elem_group->>'isGroup',
      v_elem_group->>'name',
      v_elem_group->>'avatar'
    )
  );

  -- ── 05. Lawan seluruh field nama kosong -> 'User' & 'U', bukan penonton ────
  v_s5_ok := (
    v_elem_blank IS NOT NULL
    AND jsonb_typeof(v_elem_blank->'avatarUrl') = 'null'
    AND v_elem_blank->>'name' = 'User'
    AND v_elem_blank->>'avatar' = 'U'
    AND v_elem_blank->>'otherUserId' = v_peer_blank::text
  );
  INSERT INTO _probe_201_results VALUES (
    '05_lawan_semua_nama_kosong_fallback_user_u',
    CASE WHEN v_s5_ok THEN 'PASS' ELSE 'FAIL' END,
    format(
      'avatarType=%s name=%s avatar=%s other=%s',
      jsonb_typeof(v_elem_blank->'avatarUrl'),
      v_elem_blank->>'name',
      v_elem_blank->>'avatar',
      v_elem_blank->>'otherUserId'
    )
  );

  -- ── 06. Hak EXECUTE: anon/PUBLIC ditolak, authenticated diizinkan ───────────
  v_fn_oid := to_regprocedure('public.get_user_inbox()');
  IF v_fn_oid IS NOT NULL THEN
    v_anon_exec := has_function_privilege('anon', v_fn_oid, 'EXECUTE');
    v_public_exec := has_function_privilege('public', v_fn_oid, 'EXECUTE');
    v_auth_exec := has_function_privilege('authenticated', v_fn_oid, 'EXECUTE');
  END IF;
  v_s6_ok := (
    v_fn_oid IS NOT NULL
    AND NOT v_anon_exec
    AND NOT v_public_exec
    AND v_auth_exec
  );
  INSERT INTO _probe_201_results VALUES (
    '06_grants_anon_public_ditolak_authenticated_diizinkan',
    CASE WHEN v_s6_ok THEN 'PASS' ELSE 'FAIL' END,
    format(
      'oid_ok=%s anon=%s public=%s auth=%s',
      (v_fn_oid IS NOT NULL),
      v_anon_exec,
      v_public_exec,
      v_auth_exec
    )
  );
END;
$$;

SELECT scenario, status, detail
FROM _probe_201_results
ORDER BY scenario;

ROLLBACK;
