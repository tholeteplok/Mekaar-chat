-- Probe SQL P1 — Katalog Server Feed "Apa yang Baru" (2026-12-14)
-- Prasyarat: Migrasi 157_whats_new_feed_catalog_and_rls.sql sudah live di Supabase.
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

  -- 1. anon ditolak SELECT & RPC
  BEGIN
    PERFORM set_config('request.jwt.claim.role', 'anon', true);
    PERFORM set_config('request.jwt.claim.sub', '', true);
    EXECUTE 'SET LOCAL ROLE anon';
    BEGIN
      SELECT count(*) INTO v_count FROM public.whats_new_releases;
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'anon ditolak SELECT whats_new_releases', 'FAIL', 'anon masih dapat membaca ' || v_count || ' baris');
    EXCEPTION WHEN insufficient_privilege THEN
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'anon ditolak SELECT whats_new_releases', 'PASS', SQLERRM);
    END;

    BEGIN
      SELECT count(*) INTO v_count FROM public.whats_new_cards;
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'anon ditolak SELECT whats_new_cards', 'FAIL', 'anon masih dapat membaca ' || v_count || ' baris');
    EXCEPTION WHEN insufficient_privilege THEN
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'anon ditolak SELECT whats_new_cards', 'PASS', SQLERRM);
    END;

    BEGIN
      v_payload := public.get_whats_new_feed('master');
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'anon ditolak eksekusi get_whats_new_feed', 'FAIL', 'anon berhasil memanggil RPC');
    EXCEPTION WHEN insufficient_privilege OR OTHERS THEN
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'anon ditolak eksekusi get_whats_new_feed', 'PASS', SQLERRM);
    END;
    EXECUTE 'RESET ROLE';
  EXCEPTION WHEN OTHERS THEN
    EXECUTE 'RESET ROLE';
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'anon matrix', 'FAIL', SQLERRM);
  END;

  -- 2. authenticated mode guest: hanya audience = 'all', master_only tersaring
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

    IF v_cards_count = 1 AND v_master_only_count = 0 THEN
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'guest RLS hanya melihat audience=all (master_only tersaring)', 'PASS', 'cards=1, master_only=0');
    ELSE
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'guest RLS hanya melihat audience=all (master_only tersaring)', 'FAIL', 'cards=' || v_cards_count || ', master_only=' || v_master_only_count);
    END IF;

    v_payload := public.get_whats_new_feed('master');
    IF jsonb_array_length(v_payload -> 'cards') = 1
       AND (v_payload -> 'cards' -> 0 ->> 'audience') = 'all' THEN
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'RPC get_whats_new_feed tetap menyaring master_only saat header guest', 'PASS', 'cards=1 (all)');
    ELSE
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'RPC get_whats_new_feed tetap menyaring master_only saat header guest', 'FAIL', v_payload::text);
    END IF;
    EXECUTE 'RESET ROLE';
  EXCEPTION WHEN OTHERS THEN
    EXECUTE 'RESET ROLE';
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'guest matrix', 'FAIL', SQLERRM);
  END;

  -- 3. authenticated mode master: melihat all + master_only
  BEGIN
    PERFORM set_config('request.headers', '{"x-mekaar-vault-space":"master"}', true);
    EXECUTE 'SET LOCAL ROLE authenticated';

    SELECT count(*) INTO v_cards_count
    FROM public.whats_new_cards
    WHERE release_id = v_release_id;

    IF v_cards_count = 2 THEN
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'master RLS melihat all dan master_only', 'PASS', 'cards=2');
    ELSE
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'master RLS melihat all dan master_only', 'FAIL', 'cards=' || v_cards_count);
    END IF;
    EXECUTE 'RESET ROLE';
  EXCEPTION WHEN OTHERS THEN
    EXECUTE 'RESET ROLE';
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'master matrix', 'FAIL', SQLERRM);
  END;

  -- 4. authenticated mode duress: 0 baris
  BEGIN
    PERFORM set_config('request.headers', '{"x-mekaar-vault-space":"duress"}', true);
    EXECUTE 'SET LOCAL ROLE authenticated';

    SELECT count(*) INTO v_cards_count
    FROM public.whats_new_cards
    WHERE release_id = v_release_id;

    v_payload := public.get_whats_new_feed('master');
    IF v_cards_count = 0 AND (v_payload ->> 'release') IS NULL THEN
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'duress tidak menerima release maupun cards', 'PASS', 'cards=0, release=null');
    ELSE
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'duress tidak menerima release maupun cards', 'FAIL', 'cards=' || v_cards_count);
    END IF;
    EXECUTE 'RESET ROLE';
  EXCEPTION WHEN OTHERS THEN
    EXECUTE 'RESET ROLE';
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'duress matrix', 'FAIL', SQLERRM);
  END;

  -- 5. authenticated non-admin ditolak tulis
  BEGIN
    PERFORM set_config('request.headers', '{"x-mekaar-vault-space":"master"}', true);
    EXECUTE 'SET LOCAL ROLE authenticated';
    BEGIN
      INSERT INTO public.whats_new_releases (version, title_id, title_en, github_url, is_active)
      VALUES ('0.0.1-evil', 'Evil', 'Evil', 'https://github.com/evil', true);
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'authenticated non-admin ditolak INSERT', 'FAIL', 'INSERT berhasil oleh non-admin');
    EXCEPTION WHEN insufficient_privilege OR OTHERS THEN
      INSERT INTO _probe_results (bagian, skenario, hasil, detail)
      VALUES ('P1', 'authenticated non-admin ditolak INSERT', 'PASS', SQLERRM);
    END;
    EXECUTE 'RESET ROLE';
  EXCEPTION WHEN OTHERS THEN
    EXECUTE 'RESET ROLE';
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'non-admin write check', 'FAIL', SQLERRM);
  END;

  -- 6. Info admin jika tersedia
  IF v_admin_uid IS NOT NULL THEN
    INSERT INTO _probe_results (bagian, skenario, hasil, detail)
    VALUES ('P1', 'profil admin tersedia untuk uji tulis admin', 'INFO', v_admin_uid::text);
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
