-- ==============================================================================
-- probe_c27_room_participants_pagination.sql
-- Verifikasi server pendukung C27 (probe sentinel pra-cutoff terpaginasi):
-- klien membaca room_participants per halaman berurutan room_id dan hanya
-- boleh menandai evaluasi retroaktif selesai permanen sesudah SELURUH
-- halaman terbaca. Probe ini membuktikan prasyarat servernya:
--   1. Kolom yang dibaca probe klien ada dengan tipe yang diharapkan.
--   2. (room_id, profile_id) unik sehingga urutan room_id per profil
--      stabil untuk paginasi range (tidak ada baris loncat/dobel).
--   3. Paginasi range atas data nyata profil terbanyak menghasilkan
--      jumlah yang sama persis dengan hitungan total (kelengkapan).
--
-- Prasyarat:
--   - Migrasi sampai 206 sudah live (history_cleared_at + RPC cutoff).
--   - Dijalankan sebagai role pemilik/postgres pada sesi bersih.
--   - Hanya baca; dibungkus BEGIN..ROLLBACK, tanpa efek permanen.
--
-- Hasil yang diharapkan: seluruh baris berstatus 'PASS'.
-- Catatan: kelengkapan paginasi klien sendiri dibuktikan tes Dart
-- fetchPaginatedRows; probe ini tidak mengklaim perilaku klien live.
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
  v_dup_count BIGINT;
  v_profile UUID;
  v_total BIGINT;
  v_paged BIGINT;
  v_page BIGINT;
  v_offset INT;
  v_page_size CONSTANT INT := 500;
BEGIN
  -- 1. Kolom probe klien.
  SELECT string_agg(want.tbl || '.' || want.col, ', ')
    INTO v_missing
  FROM (VALUES
    ('room_participants', 'room_id'),
    ('room_participants', 'profile_id'),
    ('room_participants', 'history_cleared_at'),
    ('messages', 'id'),
    ('messages', 'room_id'),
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
    'C27 kolom probe klien ada',
    CASE WHEN v_missing IS NULL THEN 'PASS' ELSE 'FAIL' END,
    COALESCE('hilang: ' || v_missing, 'semua kolom ada')
  );

  -- 2. Keunikan (room_id, profile_id) untuk urutan paginasi stabil.
  SELECT count(*) INTO v_dup_count
  FROM (
    SELECT room_id, profile_id
    FROM public.room_participants
    GROUP BY room_id, profile_id
    HAVING count(*) > 1
  ) dup;
  INSERT INTO _probe_c27_results VALUES (
    'C27 (room_id, profile_id) unik',
    CASE WHEN v_dup_count = 0 THEN 'PASS' ELSE 'FAIL' END,
    'pasangan dobel: ' || v_dup_count
  );

  -- 3. Kelengkapan paginasi range pada profil dengan peserta terbanyak.
  SELECT profile_id, count(*) INTO v_profile, v_total
  FROM public.room_participants
  GROUP BY profile_id
  ORDER BY count(*) DESC
  LIMIT 1;
  IF v_profile IS NULL THEN
    INSERT INTO _probe_c27_results VALUES (
      'C27 paginasi range lengkap atas data nyata',
      'PASS',
      'room_participants kosong; tidak ada baris yang dapat terlewat'
    );
  ELSE
    v_paged := 0;
    v_offset := 0;
    LOOP
      SELECT count(*) INTO v_page
      FROM (
        SELECT room_id
        FROM public.room_participants
        WHERE profile_id = v_profile
        ORDER BY room_id
        LIMIT v_page_size OFFSET v_offset
      ) page_rows;
      v_paged := v_paged + v_page;
      EXIT WHEN v_page < v_page_size;
      v_offset := v_offset + v_page_size;
    END LOOP;
    INSERT INTO _probe_c27_results VALUES (
      'C27 paginasi range lengkap atas data nyata',
      CASE WHEN v_paged = v_total THEN 'PASS' ELSE 'FAIL' END,
      'total=' || v_total || ' terpaginasi=' || v_paged
        || ' ukuran_halaman=' || v_page_size
    );
  END IF;
END $$;

SELECT scenario, status, detail
FROM _probe_c27_results
ORDER BY scenario;

ROLLBACK;
