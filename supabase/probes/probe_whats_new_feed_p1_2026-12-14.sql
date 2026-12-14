-- Probe SQL P1 — Katalog Server Feed "Apa yang Baru" (2026-12-14)
-- Prasyarat: Migrasi 157 & 158 sudah live di Supabase.
-- Catatan: Penyaringan mode (guest/master/duress) adalah penyaring tampilan;
-- batas keamanan kerasnya adalah anon ditolak dan tulis hanya admin/service_role.
-- Aman dijalankan berulang kali di Supabase SQL Editor (BEGIN ... ROLLBACK).

BEGIN;

CREATE TEMP TABLE _probe_results (
  seq serial,
  bagian text,
  skenario text,
  hasil text,
  detail text
) ON COMMIT DROP;

DO $$
DECLARE
  v_release_id uuid := gen_random_uuid();
  v_non_admin_uid uuid;
  v_admin_uid uuid;
  v_count integer;
  v_payload jsonb;
  v_cards_count integer;
  v_master_only_count integer;
  v_passed boolean;
  v_detail text;
BEGIN
  -- Ambil 1 user non-admin dan 1 user admin bila tersedia, atau pakai dummy UUID
  SELECT id INTO v_non_admin_uid FROM public.profiles WHERE COALESCE(is_admin, false) = false LIMIT 1;
  IF v_non_admin_uid IS NULL THEN
    v_non_admin_uid := '00000000-0000-4000-8000-000000000101'::uuid;
  END IF;

  SELECT id INTO v_admin_uid FROM public.profiles WHERE is_admin = true LIMIT 1;

  -- Seed data uji sementara sebagai service_role / owner transaksi
  INSERT INTO public.whats_new_releases (id, version, title_id, title_en, github_url, is_active)
  VALUES (
    v_release_id,
    '99.99.99-probe',
    'Rilis Uji Feed',
    'Feed Test Release',
    'https://github.com/tholeteplok/Mekaar-chat/releases/tag/v99.99.99',
    true
  );

  INSERT INTO public.whats_new_cards (
    release_id, sort_order, audience, media_type, media_url, sha256, bytes, caption_id, caption_en
  ) VALUES
  (
    v_release_id, 1, 'all', 'image',
    'https://media.rhytmu.space/probe_all.webp',
    repeat('a', 64), 1024,
    'Kartu umum', 'Public card'
  ),
  (
    v_release_id, 2, 'master_only', 'lottie',
    'https://media.rhytmu.space/probe_master.json',
    repeat('b', 64), 2048,
    'Kartu khusus master', 'Master only card'
  );

  INSERT INTO _probe_results (bagian, skenario, hasil, detail)
  VALUES ('P1', 'service_role dapat menyisipkan release + cards', 'PASS', 'Seed berhasil pada ' || v_release_id::text);

  -- 0b. service_role ditolak menyisipkan URL r2.dev atau host asing
  BEGIN
    INSERT INTO public.whats_new_cards (
      release_id, sort_order, audience, media_type, media_url, sha256, bytes, caption_id, caption_en
    ) VALUES (
      v_release_id, 99, 'all', 'image',
      'https://pub-12345.r2.dev/bad.webp',
      repeat('c', 64), 512,
      'Ditolak', 'Rejected'
    );
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'service_role ditolak menyisipkan URL r2.dev', 'FAIL', 'URL r2.dev berhasil disisipkan');
  EXCEPTION WHEN check_violation THEN
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'service_role ditolak menyisipkan URL r2.dev', 'PASS', SQLERRM);
  END;

  -- 1a. anon ditolak SELECT whats_new_releases
  v_passed := false;
  v_detail := '';
  BEGIN
    PERFORM set_config('request.jwt.claim.role', 'anon', true);
    PERFORM set_config('request.jwt.claim.sub', '', true);
    PERFORM set_config('request.jwt.claims', '{"role":"anon"}', true);
    EXECUTE 'SET LOCAL ROLE anon';
    SELECT count(*) INTO v_count FROM public.whats_new_releases;
    v_detail := 'anon masih dapat membaca ' || v_count || ' baris';
  EXCEPTION WHEN insufficient_privilege THEN
    v_passed := true;
    v_detail := SQLERRM;
  WHEN OTHERS THEN
    v_detail := SQLERRM;
  END;
  EXECUTE 'RESET ROLE';
  INSERT INTO _probe_results (bagian, skenario, hasil, detail)
  VALUES ('P1', 'anon ditolak SELECT whats_new_releases', CASE WHEN v_passed THEN 'PASS' ELSE 'FAIL' END, v_detail);

  -- 1b. anon ditolak SELECT whats_new_cards
  v_passed := false;
  v_detail := '';
  BEGIN
    PERFORM set_config('request.jwt.claim.role', 'anon', true);
    PERFORM set_config('request.jwt.claim.sub', '', true);
    PERFORM set_config('request.jwt.claims', '{"role":"anon"}', true);
    EXECUTE 'SET LOCAL ROLE anon';
    SELECT count(*) INTO v_count FROM public.whats_new_cards;
    v_detail := 'anon masih dapat membaca ' || v_count || ' baris';
  EXCEPTION WHEN insufficient_privilege THEN
    v_passed := true;
    v_detail := SQLERRM;
  WHEN OTHERS THEN
    v_detail := SQLERRM;
  END;
  EXECUTE 'RESET ROLE';
  INSERT INTO _probe_results (bagian, skenario, hasil, detail)
  VALUES ('P1', 'anon ditolak SELECT whats_new_cards', CASE WHEN v_passed THEN 'PASS' ELSE 'FAIL' END, v_detail);

  -- 1c. anon ditolak eksekusi get_whats_new_feed
  v_passed := false;
  v_detail := '';
  BEGIN
    PERFORM set_config('request.jwt.claim.role', 'anon', true);
    PERFORM set_config('request.jwt.claim.sub', '', true);
    PERFORM set_config('request.jwt.claims', '{"role":"anon"}', true);
    EXECUTE 'SET LOCAL ROLE anon';
    v_payload := public.get_whats_new_feed('master');
    v_detail := 'anon berhasil memanggil RPC';
  EXCEPTION WHEN OTHERS THEN
    v_passed := true;
    v_detail := SQLERRM;
  END;
  EXECUTE 'RESET ROLE';
  INSERT INTO _probe_results (bagian, skenario, hasil, detail)
  VALUES ('P1', 'anon ditolak eksekusi get_whats_new_feed', CASE WHEN v_passed THEN 'PASS' ELSE 'FAIL' END, v_detail);

  -- 2. authenticated mode guest: hanya audience = 'all', master_only tersaring
  v_cards_count := -1;
  v_master_only_count := -1;
  v_payload := NULL;
  v_detail := '';
  BEGIN
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_non_admin_uid::text, true);
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_non_admin_uid, 'role', 'authenticated')::text, true);
    PERFORM set_config('request.headers', '{"x-mekaar-vault-space":"guest"}', true);
    EXECUTE 'SET LOCAL ROLE authenticated';

    SELECT count(*) INTO v_cards_count
    FROM public.whats_new_cards
    WHERE release_id = v_release_id;

    SELECT count(*) INTO v_master_only_count
    FROM public.whats_new_cards
    WHERE release_id = v_release_id AND audience = 'master_only';

    v_payload := public.get_whats_new_feed('guest');
  EXCEPTION WHEN OTHERS THEN
    v_detail := SQLERRM;
  END;
  EXECUTE 'RESET ROLE';

  IF v_detail = '' AND v_cards_count = 1 AND v_master_only_count = 0 THEN
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'guest RLS hanya melihat audience=all (master_only tersaring)', 'PASS', 'cards=1, master_only=0');
  ELSE
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'guest RLS hanya melihat audience=all (master_only tersaring)', 'FAIL', COALESCE(NULLIF(v_detail, ''), 'cards=' || v_cards_count || ', master_only=' || v_master_only_count));
  END IF;

  IF v_detail = '' AND v_payload IS NOT NULL
     AND jsonb_array_length(v_payload -> 'cards') = 1
     AND (v_payload -> 'cards' -> 0 ->> 'audience') = 'all' THEN
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'RPC get_whats_new_feed(''guest'') hanya menerima audience=all', 'PASS', 'cards=1 (all)');
  ELSE
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'RPC get_whats_new_feed(''guest'') hanya menerima audience=all', 'FAIL', COALESCE(NULLIF(v_detail, ''), COALESCE(v_payload::text, 'null')));
  END IF;

  -- 3. authenticated mode master: melihat all + master_only
  v_cards_count := -1;
  v_detail := '';
  BEGIN
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_non_admin_uid::text, true);
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_non_admin_uid, 'role', 'authenticated')::text, true);
    PERFORM set_config('request.headers', '{"x-mekaar-vault-space":"master"}', true);
    EXECUTE 'SET LOCAL ROLE authenticated';

    SELECT count(*) INTO v_cards_count
    FROM public.whats_new_cards
    WHERE release_id = v_release_id;
  EXCEPTION WHEN OTHERS THEN
    v_detail := SQLERRM;
  END;
  EXECUTE 'RESET ROLE';

  IF v_detail = '' AND v_cards_count = 2 THEN
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'master RLS melihat all dan master_only', 'PASS', 'cards=2');
  ELSE
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'master RLS melihat all dan master_only', 'FAIL', COALESCE(NULLIF(v_detail, ''), 'cards=' || v_cards_count));
  END IF;

  -- 4. authenticated mode duress: 0 baris
  v_cards_count := -1;
  v_payload := NULL;
  v_detail := '';
  BEGIN
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_non_admin_uid::text, true);
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_non_admin_uid, 'role', 'authenticated')::text, true);
    PERFORM set_config('request.headers', '{"x-mekaar-vault-space":"duress"}', true);
    EXECUTE 'SET LOCAL ROLE authenticated';

    SELECT count(*) INTO v_cards_count
    FROM public.whats_new_cards
    WHERE release_id = v_release_id;

    v_payload := public.get_whats_new_feed('master');
  EXCEPTION WHEN OTHERS THEN
    v_detail := SQLERRM;
  END;
  EXECUTE 'RESET ROLE';

  IF v_detail = '' AND v_cards_count = 0 AND v_payload IS NOT NULL AND (v_payload ->> 'release') IS NULL THEN
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'duress tidak menerima release maupun cards', 'PASS', 'cards=0, release=null');
  ELSE
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'duress tidak menerima release maupun cards', 'FAIL', COALESCE(NULLIF(v_detail, ''), 'cards=' || v_cards_count));
  END IF;

  -- 5. authenticated non-admin ditolak tulis
  v_passed := false;
  v_detail := '';
  BEGIN
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_non_admin_uid::text, true);
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_non_admin_uid, 'role', 'authenticated')::text, true);
    PERFORM set_config('request.headers', '{"x-mekaar-vault-space":"master"}', true);
    EXECUTE 'SET LOCAL ROLE authenticated';
    INSERT INTO public.whats_new_releases (version, title_id, title_en, github_url, is_active)
    VALUES ('0.0.1-evil', 'Evil', 'Evil', 'https://github.com/evil', true);
    v_detail := 'INSERT berhasil oleh non-admin';
  EXCEPTION WHEN OTHERS THEN
    v_passed := true;
    v_detail := SQLERRM;
  END;
  EXECUTE 'RESET ROLE';
  INSERT INTO _probe_results (bagian, skenario, hasil, detail)
  VALUES ('P1', 'authenticated non-admin ditolak INSERT', CASE WHEN v_passed THEN 'PASS' ELSE 'FAIL' END, v_detail);

  -- 5b. authenticated tanpa header mode -> RLS default 'guest' (hanya audience=all),
  --     sedangkan RPC get_whats_new_feed('master') tanpa header menerima master_only (Rekomendasi B)
  v_cards_count := -1;
  v_master_only_count := -1;
  v_payload := NULL;
  v_detail := '';
  BEGIN
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_non_admin_uid::text, true);
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_non_admin_uid, 'role', 'authenticated')::text, true);
    PERFORM set_config('request.headers', '', true);
    EXECUTE 'SET LOCAL ROLE authenticated';

    SELECT count(*) INTO v_cards_count
    FROM public.whats_new_cards
    WHERE release_id = v_release_id;

    SELECT count(*) INTO v_master_only_count
    FROM public.whats_new_cards
    WHERE release_id = v_release_id AND audience = 'master_only';

    v_payload := public.get_whats_new_feed('master');
  EXCEPTION WHEN OTHERS THEN
    v_detail := SQLERRM;
  END;
  EXECUTE 'RESET ROLE';

  IF v_detail = '' AND v_cards_count = 1 AND v_master_only_count = 0 THEN
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'authenticated tanpa header mode default guest (hanya audience=all)', 'PASS', 'cards=1, master_only=0');
  ELSE
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'authenticated tanpa header mode default guest (hanya audience=all)', 'FAIL', COALESCE(NULLIF(v_detail, ''), 'cards=' || v_cards_count || ', master_only=' || v_master_only_count));
  END IF;

  IF v_detail = '' AND v_payload IS NOT NULL AND jsonb_array_length(v_payload -> 'cards') = 2 THEN
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'RPC get_whats_new_feed(''master'') tanpa header menerima master_only', 'PASS', 'cards=2 (all+master_only)');
  ELSE
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'RPC get_whats_new_feed(''master'') tanpa header menerima master_only', 'FAIL', COALESCE(NULLIF(v_detail, ''), COALESCE(v_payload::text, 'null')));
  END IF;

  -- 6. authenticated admin dapat tulis (jika profil admin tersedia)
  IF v_admin_uid IS NOT NULL THEN
    v_passed := false;
    v_detail := '';
    BEGIN
      PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
      PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
      PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid, 'role', 'authenticated')::text, true);
      PERFORM set_config('request.headers', '{"x-mekaar-vault-space":"master"}', true);
      EXECUTE 'SET LOCAL ROLE authenticated';
      INSERT INTO public.whats_new_releases (version, title_id, title_en, github_url, is_active)
      VALUES ('99.99.98-admin-probe', 'Admin Probe', 'Admin Probe', 'https://github.com/tholeteplok/Mekaar-chat', false);
      v_passed := true;
      v_detail := 'Admin ' || v_admin_uid::text || ' berhasil INSERT';
    EXCEPTION WHEN OTHERS THEN
      v_detail := SQLERRM;
    END;
    EXECUTE 'RESET ROLE';
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'authenticated admin dapat INSERT whats_new_releases', CASE WHEN v_passed THEN 'PASS' ELSE 'FAIL' END, v_detail);
  ELSE
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'profil admin belum ada di DB uji', 'INFO', 'Dilewati (service_role sudah teruji PASS)');
  END IF;
END;
$$;

SELECT bagian, skenario, hasil, detail
FROM _probe_results
ORDER BY seq;

ROLLBACK;
