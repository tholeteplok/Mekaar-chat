-- ==============================================================================
-- Probe SQL Baca-Saja: Migrasi 195 (Identitas Replika Penuh group_invitations)
--
-- Prasyarat:
--   Migrasi 187_group_invitations_approval_and_cron.sql dan migrasi
--   195_group_invitations_replica_identity_full.sql sudah diterapkan (live).
-- Sifat:
--   Murni baca-saja (tanpa mutasi data atau skema).
-- Hasil diharapkan:
--   Seluruh 3 pemeriksaan mengembalikan status = 'PASS':
--   - 01_tabel_group_invitations_ada
--   - 02_relreplident_full
--   - 03_terdaftar_di_supabase_realtime
-- ==============================================================================

WITH tbl AS (
  SELECT
    c.oid,
    c.relreplident::TEXT AS relreplident
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relname = 'group_invitations'
    AND c.relkind = 'r'
),
pub AS (
  SELECT EXISTS (
    SELECT 1
    FROM pg_publication_tables pt
    WHERE pt.pubname = 'supabase_realtime'
      AND pt.schemaname = 'public'
      AND pt.tablename = 'group_invitations'
  ) AS in_realtime_pub
)
SELECT
  check_name,
  status,
  detail
FROM (
  SELECT
    '01_tabel_group_invitations_ada' AS check_name,
    CASE WHEN EXISTS (SELECT 1 FROM tbl) THEN 'PASS' ELSE 'FAIL' END AS status,
    format('exists=%s', EXISTS (SELECT 1 FROM tbl)) AS detail
  UNION ALL
  SELECT
    '02_relreplident_full' AS check_name,
    CASE
      WHEN COALESCE((SELECT relreplident FROM tbl LIMIT 1), '') = 'f' THEN 'PASS'
      ELSE 'FAIL'
    END AS status,
    format('relreplident=%s', COALESCE((SELECT relreplident FROM tbl LIMIT 1), 'missing')) AS detail
  UNION ALL
  SELECT
    '03_terdaftar_di_supabase_realtime' AS check_name,
    CASE WHEN (SELECT in_realtime_pub FROM pub) THEN 'PASS' ELSE 'FAIL' END AS status,
    format('in_supabase_realtime=%s', (SELECT in_realtime_pub FROM pub)) AS detail
) checks
ORDER BY check_name;
