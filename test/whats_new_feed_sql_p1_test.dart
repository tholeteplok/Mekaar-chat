import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('P1 — Katalog Server Feed Apa yang Baru (Migrasi 157 & Probe SQL)', () {
    final migrationFile = File(
      'supabase/migrations/157_whats_new_feed_catalog_and_rls.sql',
    );
    final probeFile = File(
      'supabase/probes/probe_whats_new_feed_p1_2026-12-14.sql',
    );

    test('migrasi 157 mendefinisikan skema lengkap whats_new_releases & whats_new_cards + RLS fail-closed', () {
      expect(migrationFile.existsSync(), isTrue);
      final sql = migrationFile.readAsStringSync();

      // Kolom whats_new_releases
      for (final col in [
        'CREATE TABLE IF NOT EXISTS public.whats_new_releases',
        'version text NOT NULL UNIQUE',
        'title_id text NOT NULL',
        'title_en text NOT NULL',
        'published_at timestamptz',
        'github_url text NOT NULL',
        'is_active boolean NOT NULL',
      ]) {
        expect(sql, contains(col));
      }

      // Kolom & constraint whats_new_cards
      for (final col in [
        'CREATE TABLE IF NOT EXISTS public.whats_new_cards',
        'release_id uuid NOT NULL REFERENCES public.whats_new_releases(id) ON DELETE CASCADE',
        'sort_order integer NOT NULL',
        "audience text NOT NULL CHECK (audience IN ('all', 'master_only'))",
        "media_type text NOT NULL CHECK (media_type IN ('image', 'lottie', 'video'))",
        "media_url text NOT NULL CHECK (media_url ~ '^https://media\\.rhytmu\\.space/.+')",
        "sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}\$')",
        'bytes bigint NOT NULL CHECK (bytes > 0)',
        'caption_id text NOT NULL',
        'caption_en text NOT NULL',
      ]) {
        expect(sql, contains(col));
      }

      // RLS & hak akses ketat
      expect(sql, contains('ENABLE ROW LEVEL SECURITY'));
      expect(sql, contains('REVOKE ALL ON TABLE public.whats_new_releases FROM PUBLIC, anon'));
      expect(sql, contains('REVOKE ALL ON TABLE public.whats_new_cards FROM PUBLIC, anon'));
      expect(sql, contains('GRANT SELECT ON TABLE public.whats_new_releases TO authenticated'));
      expect(sql, contains('GRANT SELECT ON TABLE public.whats_new_cards TO authenticated'));
      expect(sql, contains('GRANT ALL ON TABLE public.whats_new_releases TO service_role'));
      expect(sql, contains('GRANT ALL ON TABLE public.whats_new_cards TO service_role'));
      expect(sql, contains("p.is_admin = true"));
      expect(sql, contains("public.whats_new_effective_mode() <> 'duress'"));
      expect(sql, contains("audience = 'all'"));
      expect(sql, isNot(contains('current_user')));
    });

    test('probe SQL siap tempel mencakup BEGIN..ROLLBACK dan seluruh matriks peran (anon, guest, master, duress, write)', () {
      expect(probeFile.existsSync(), isTrue);
      final probe = probeFile.readAsStringSync();

      expect(probe, contains('BEGIN;'));
      expect(probe, contains('ROLLBACK;'));
      expect(probe, contains("'PASS'"));
      expect(probe, contains("'FAIL'"));
      expect(probe, contains('SET LOCAL ROLE anon'));
      expect(probe, contains('x-mekaar-vault-space'));
      expect(probe, contains('guest'));
      expect(probe, contains('duress'));
      expect(probe, contains('master_only'));
      expect(probe, contains('https://media.rhytmu.space/'));
      expect(probe, contains('service_role ditolak menyisipkan URL r2.dev'));
      expect(probe, contains('authenticated non-admin ditolak INSERT'));
      expect(probe, contains('authenticated tanpa header mode default guest'));
      expect(probe, contains("get_whats_new_feed(''master'') tanpa header menerima master_only"));
      expect(probe, contains("get_whats_new_feed(''guest'') hanya menerima audience=all"));
      expect(probe, contains('penyaring tampilan'));
      expect(probe, isNot(contains('fail-closed per mode')));
    });

    test('migrasi 158 memperketat default guest, REVOKE DR-01 lengkap, dan komentar jujur', () {
      final mig158 = File(
        'supabase/migrations/158_harden_whats_new_feed_defaults_and_grants.sql',
      );
      expect(mig158.existsSync(), isTrue);
      final sql = mig158.readAsStringSync();

      expect(sql, contains("COALESCE(v_jwt_mode, v_header_mode, 'guest')"));
      expect(sql, contains('CREATE FUNCTION public.get_whats_new_feed'));
      expect(sql, contains('SECURITY DEFINER'));
      expect(sql, contains("IF auth.uid() IS NULL THEN"));
      expect(sql, isNot(contains('current_user')));
      expect(sql, isNot(contains("IF v_eff_mode = 'guest' THEN")));
      expect(sql, contains('REVOKE ALL ON TABLE public.whats_new_releases FROM PUBLIC, anon, authenticated'));
      expect(sql, contains('REVOKE ALL ON TABLE public.whats_new_cards FROM PUBLIC, anon, authenticated'));
      expect(sql, contains('REVOKE ALL ON FUNCTION public.whats_new_effective_mode() FROM PUBLIC, anon, authenticated'));
      expect(sql, contains('REVOKE ALL ON FUNCTION public.get_whats_new_feed(text) FROM PUBLIC, anon, authenticated'));
      expect(sql, contains('PENYARING TAMPILAN'));
      expect(sql, isNot(contains('fail-closed per mode')));
    });
  });
}
