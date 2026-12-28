-- ============================================================================
-- MEKAAR 3.0 — Probe Rollback-Safe: Validasi Eksekusi Migrasi 197
--   (guard_username_format + fallback OAuth anti-tabrakan / interleaving)
-- ============================================================================
-- Tujuan:
--   Menguji perilaku runtime trigger Migrasi 197 secara aman (BEGIN ...
--   ROLLBACK, seluruh baris uji hilang setelah selesai):
--     01. guard_username_format menolak <6, pemisah pinggir, >1 pemisah, tanpa alnum
--     02. Metadata username eksplisit invalid gagal (tidak disanitasi diam-diam)
--     03. Dua pendaftaran fallback OAuth dengan awalan email sama:
--         akun ke-1 mendapat kandidat polos, akun ke-2 mendapat sufiks valid
--     04. Fallback OAuth yang bentrok tombstone aktif tidak gagal dan mendapat sufiks
--     05. Fallback OAuth dari email dengan pemisah ganda/pinggir atau <6 karakter
--         menghasilkan username valid (sanitasi / basis u+id)
--
-- Prasyarat:
--   - Migrasi 197 sudah diterapkan pada proyek Supabase target.
--   - Jalankan di Supabase SQL Editor sebagai role postgres / service_role.
-- ============================================================================

BEGIN;

CREATE TEMP TABLE _probe_197_exec (
  seq SERIAL,
  skenario TEXT NOT NULL,
  hasil TEXT NOT NULL CHECK (hasil IN ('PASS', 'FAIL')),
  detail TEXT NOT NULL
) ON COMMIT DROP;

DO $exec197$
DECLARE
  v_tag TEXT := substr(md5(random()::text), 1, 6);
  v_uid_meta_bad UUID := gen_random_uuid();
  v_uid_fb1 UUID := gen_random_uuid();
  v_uid_fb2 UUID := gen_random_uuid();
  v_uid_tomb UUID := gen_random_uuid();
  v_uid_dirty UUID := gen_random_uuid();
  v_uid_short UUID := gen_random_uuid();

  v_uname_fb1 TEXT;
  v_uname_fb2 TEXT;
  v_uname_tomb TEXT;
  v_uname_dirty TEXT;
  v_uname_short TEXT;

  v_rejected_count INTEGER := 0;
  v_meta_rejected BOOLEAN := FALSE;
  v_bad TEXT;
  v_expected_plain TEXT := 'probe.' || v_tag;
  v_tomb_target TEXT := 'tomb.' || v_tag;
BEGIN
  -- 01. guard_username_format menolak input terlarang
  FOREACH v_bad IN ARRAY ARRAY[
    'abcde', 'ab-cd', '......', '.abcde', 'abcde.', '-abcde', 'abcde-',
    'a..bcde', 'alex.id-x', 'a.b-c.09', 'Budi01', 'alex_id', 'budi 01'
  ] LOOP
    BEGIN
      INSERT INTO auth.users (id, email, raw_user_meta_data, aud, role)
      VALUES (
        gen_random_uuid(),
        'bad-' || substr(md5(random()::text), 1, 8) || '@probe.local',
        jsonb_build_object('username', v_bad),
        'authenticated',
        'authenticated'
      );
    EXCEPTION WHEN invalid_parameter_value THEN
      v_rejected_count := v_rejected_count + 1;
    END;
  END LOOP;

  INSERT INTO _probe_197_exec (skenario, hasil, detail)
  VALUES (
    '01_guard_tolak_format_invalid',
    CASE WHEN v_rejected_count = 13 THEN 'PASS' ELSE 'FAIL' END,
    format('rejected=%s/13', v_rejected_count)
  );

  -- 02. Metadata eksplisit invalid gagal (tidak disanitasi diam-diam)
  BEGIN
    INSERT INTO auth.users (id, email, raw_user_meta_data, aud, role)
    VALUES (
      v_uid_meta_bad,
      'meta.' || v_tag || '@probe.local',
      jsonb_build_object('username', 'alex.id-x'),
      'authenticated',
      'authenticated'
    );
  EXCEPTION WHEN invalid_parameter_value THEN
    v_meta_rejected := TRUE;
  END;

  INSERT INTO _probe_197_exec (skenario, hasil, detail)
  VALUES (
    '02_metadata_eksplisit_tidak_disanitasi_diam_diam',
    CASE WHEN v_meta_rejected THEN 'PASS' ELSE 'FAIL' END,
    format('rejected=%s', v_meta_rejected)
  );

  -- 03. Dua pendaftaran fallback OAuth dengan awalan email sama (anti-tabrakan)
  INSERT INTO auth.users (id, email, raw_user_meta_data, aud, role)
  VALUES (v_uid_fb1, v_expected_plain || '@first.probe.local', '{}'::jsonb, 'authenticated', 'authenticated');

  INSERT INTO auth.users (id, email, raw_user_meta_data, aud, role)
  VALUES (v_uid_fb2, v_expected_plain || '@second.probe.local', '{}'::jsonb, 'authenticated', 'authenticated');

  SELECT username INTO v_uname_fb1 FROM public.profiles WHERE id = v_uid_fb1;
  SELECT username INTO v_uname_fb2 FROM public.profiles WHERE id = v_uid_fb2;

  INSERT INTO _probe_197_exec (skenario, hasil, detail)
  VALUES (
    '03_fallback_oauth_awalan_sama_polos_dan_sufiks',
    CASE WHEN v_uname_fb1 = v_expected_plain
          AND v_uname_fb2 IS NOT NULL
          AND v_uname_fb2 <> v_uname_fb1
          AND v_uname_fb2 LIKE v_expected_plain || '%'
          AND length(v_uname_fb2) BETWEEN 6 AND 30
          AND v_uname_fb2 ~ '^[a-z0-9]+([.-][a-z0-9]+)?$'
         THEN 'PASS' ELSE 'FAIL' END,
    format('first=%s, second=%s', v_uname_fb1, v_uname_fb2)
  );

  -- 04. Fallback OAuth yang bentrok tombstone aktif tetap berhasil dengan sufiks
  INSERT INTO public.deleted_username_tombstones (username_lower, deleted_at, expires_at)
  VALUES (v_tomb_target, now(), now() + INTERVAL '30 days')
  ON CONFLICT (username_lower) DO UPDATE SET expires_at = now() + INTERVAL '30 days';

  INSERT INTO auth.users (id, email, raw_user_meta_data, aud, role)
  VALUES (v_uid_tomb, v_tomb_target || '@probe.local', '{}'::jsonb, 'authenticated', 'authenticated');

  SELECT username INTO v_uname_tomb FROM public.profiles WHERE id = v_uid_tomb;

  INSERT INTO _probe_197_exec (skenario, hasil, detail)
  VALUES (
    '04_fallback_oauth_hindari_tombstone_aktif',
    CASE WHEN v_uname_tomb IS NOT NULL
          AND v_uname_tomb <> v_tomb_target
          AND length(v_uname_tomb) BETWEEN 6 AND 30
          AND v_uname_tomb ~ '^[a-z0-9]+([.-][a-z0-9]+)?$'
         THEN 'PASS' ELSE 'FAIL' END,
    format('tombstone=%s, assigned=%s', v_tomb_target, v_uname_tomb)
  );

  -- 05. Sanitasi awalan email kotor (pemisah ganda/pinggir) & email <6 -> basis u+id
  INSERT INTO auth.users (id, email, raw_user_meta_data, aud, role)
  VALUES (v_uid_dirty, '..a.b-c.' || v_tag || '..@probe.local', '{}'::jsonb, 'authenticated', 'authenticated');

  INSERT INTO auth.users (id, email, raw_user_meta_data, aud, role)
  VALUES (v_uid_short, '..a..b..@probe.local', '{}'::jsonb, 'authenticated', 'authenticated');

  SELECT username INTO v_uname_dirty FROM public.profiles WHERE id = v_uid_dirty;
  SELECT username INTO v_uname_short FROM public.profiles WHERE id = v_uid_short;

  INSERT INTO _probe_197_exec (skenario, hasil, detail)
  VALUES (
    '05_fallback_oauth_sanitasi_pemisah_dan_pendek_ke_u_id',
    CASE WHEN v_uname_dirty = 'a.bc' || v_tag
          AND v_uname_short LIKE 'u%'
          AND length(v_uname_short) BETWEEN 6 AND 30
          AND v_uname_short ~ '^[a-z0-9]+([.-][a-z0-9]+)?$'
         THEN 'PASS' ELSE 'FAIL' END,
    format('dirty=%s, short=%s', v_uname_dirty, v_uname_short)
  );
END;
$exec197$;

SELECT seq, skenario, hasil, detail
FROM _probe_197_exec
ORDER BY seq;

ROLLBACK;
