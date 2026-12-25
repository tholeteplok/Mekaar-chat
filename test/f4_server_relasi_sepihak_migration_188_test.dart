import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _extractFunctionBody(String sql, String functionSignaturePrefix) {
  final start = sql.indexOf(functionSignaturePrefix);
  expect(
    start,
    greaterThanOrEqualTo(0),
    reason: 'Fungsi tidak ditemukan: $functionSignaturePrefix',
  );
  final asIdx = sql.indexOf('AS \$\$', start);
  expect(asIdx, greaterThan(start));
  final endIdx = sql.indexOf('\$\$;', asIdx + 5);
  expect(endIdx, greaterThan(asIdx));
  return sql.substring(asIdx, endIdx);
}

String _extractPolicy(String sql, String policyName) {
  final marker = 'CREATE POLICY $policyName ON public.chat_requests';
  final start = sql.indexOf(marker);
  expect(start, greaterThanOrEqualTo(0), reason: 'Policy tidak ditemukan: $policyName');
  final end = sql.indexOf(';', start);
  expect(end, greaterThan(start));
  return sql.substring(start, end + 1);
}

void main() {
  group('Struktural Migrasi 188 — F-4 Relasi Sepihak', () {
    late String sql188;
    late String wave1Probe;
    late String probe188;

    setUpAll(() {
      sql188 = File(
        'supabase/migrations/188_harden_f4_bundle_access_and_chat_requests.sql',
      ).readAsStringSync();
      wave1Probe = File(
        'supabase/probes/probe_protocol_v2_wave1.sql',
      ).readAsStringSync();
      probe188 = File(
        'supabase/probes/probe_f4_relasi_sepihak_188.sql',
      ).readAsStringSync();
    });

    test(
      'can_access_v2_peer_bundle menutup oracle, blokir dulu, kontak bilateral tanpa OR satu arah, dan pending hanya arah target ke pemanggil',
      () {
        final body = _extractFunctionBody(
          sql188,
          'CREATE OR REPLACE FUNCTION public.can_access_v2_peer_bundle(',
        );

        // Pemanggilan pasangan arbitrer ditolak sebelum self-check
        final callerGuardIdx = body.indexOf('p_caller_id IS DISTINCT FROM auth.uid()');
        final selfCheckIdx = body.indexOf('IF p_caller_id = p_target_id THEN');
        final blockIdx = body.indexOf('FROM public.user_blocks ub');
        final firstAccessTrueIdx = body.indexOf('RETURN TRUE;', blockIdx);

        expect(callerGuardIdx, greaterThanOrEqualTo(0));
        expect(selfCheckIdx, greaterThan(callerGuardIdx));
        expect(blockIdx, greaterThan(selfCheckIdx));
        expect(firstAccessTrueIdx, greaterThan(blockIdx));

        // Tidak boleh ada cabang kontak OR satu arah
        expect(
          body.contains('uc.user_id = p_caller_id AND uc.contact_user_id = p_target_id'),
          isFalse,
        );
        expect(
          body.contains('uc.user_id = p_target_id AND uc.contact_user_id = p_caller_id'),
          isFalse,
        );
        expect(body, contains('FROM public.user_contacts uc_ab'));
        expect(body, contains('JOIN public.user_contacts uc_ba'));
        expect(body, contains('uc_ba.user_id = uc_ab.contact_user_id'));
        expect(body, contains('uc_ba.contact_user_id = uc_ab.user_id'));

        // Tidak boleh meloloskan pending milik pengirim
        expect(body.contains("cr.status IN ('pending', 'accepted')"), isFalse);
        expect(
          RegExp(
            r"cr\.status\s*=\s*'pending'[\s\S]{0,120}cr\.sender_id\s*=\s*p_caller_id",
          ).hasMatch(body),
          isFalse,
        );
        expect(body, contains("cr.status = 'accepted'"));
        expect(body, contains("cr.status = 'pending'"));
        expect(body, contains('cr.sender_id = p_target_id'));
        expect(body, contains('cr.receiver_id = p_caller_id'));

        // Mode everyone lolos sesudah blokir dua arah
        expect(body, contains("p.chat_invitation_mode = 'everyone'"));

        // Peserta aktif room dipertahankan
        expect(body, contains('FROM public.room_participants rp_a'));
        expect(body, contains('rp_a.deleted_at IS NULL'));
        expect(body, contains('rp_b.deleted_at IS NULL'));
      },
    );

    test('kebijakan INSERT/UPDATE chat_requests memuat aktor dan transisi status ketat', () {
      final insertPolicy = _extractPolicy(sql188, 'chat_requests_insert_sender');
      expect(insertPolicy, contains('FOR INSERT TO authenticated'));
      expect(insertPolicy, contains('sender_id = auth.uid()'));
      expect(insertPolicy, contains('receiver_id <> sender_id'));
      expect(insertPolicy, contains("status = 'pending'"));

      final updatePolicy = _extractPolicy(sql188, 'chat_requests_update_receiver');
      expect(updatePolicy, contains('FOR UPDATE TO authenticated'));
      expect(updatePolicy, contains('receiver_id = auth.uid()'));
      expect(updatePolicy.contains('sender_id = auth.uid()'), isFalse);
      expect(updatePolicy, contains("status = 'pending'"));
      expect(updatePolicy, contains("status IN ('accepted', 'rejected', 'blocked')"));
    });

    test('get_or_create_direct_room memeriksa mode target, blokir, room lama, dan dasar sah sebelum INSERT', () {
      final body = _extractFunctionBody(
        sql188,
        'CREATE OR REPLACE FUNCTION public.get_or_create_direct_room(',
      );

      final modeIdx = body.indexOf('p.chat_invitation_mode');
      final blockIdx = body.indexOf('FROM public.user_blocks ub');
      final existingIdx = body.indexOf('IF existing_room_id IS NOT NULL THEN');
      final basisGateIdx = body.indexOf('IF NOT v_has_valid_basis THEN');
      final insertRoomIdx = body.indexOf('INSERT INTO public.chat_rooms');
      final insertContactsIdx = body.indexOf('INSERT INTO public.user_contacts');

      expect(modeIdx, greaterThanOrEqualTo(0));
      expect(blockIdx, greaterThan(modeIdx));
      expect(existingIdx, greaterThan(blockIdx));
      expect(basisGateIdx, greaterThan(existingIdx));
      expect(insertRoomIdx, greaterThan(basisGateIdx));
      expect(insertContactsIdx, greaterThan(basisGateIdx));
      expect(body, contains("v_target_mode = 'everyone'"));
      expect(body, contains('JOIN public.user_contacts uc_ba'));
      expect(body, contains("cr.status = 'accepted'"));
      expect(body, contains("USING ERRCODE = '42501'"));
    });

    test('indeks unik parsial pending disertai detektor duplikat tanpa DELETE diam-diam', () {
      expect(
        sql188,
        contains('CREATE UNIQUE INDEX IF NOT EXISTS uq_chat_requests_active_pending_pair'),
      );
      expect(sql188, contains('ON public.chat_requests (sender_id, receiver_id)'));
      expect(sql188, contains("WHERE status = 'pending'"));
      expect(sql188, contains('HAVING COUNT(*) > 1'));
      expect(
        RegExp(r'DELETE\s+FROM\s+public\.chat_requests', caseSensitive: false)
            .hasMatch(sql188),
        isFalse,
      );
    });

    test('has_accepted_chat_relation terikat auth.uid() dan aman dari oracle', () {
      final body = _extractFunctionBody(
        sql188,
        'CREATE OR REPLACE FUNCTION public.has_accepted_chat_relation(',
      );
      expect(body, contains('v_caller_id UUID := auth.uid()'));
      expect(body, contains("cr.status = 'accepted'"));
      expect(body, contains('JOIN public.user_contacts uc_ba'));
      expect(body, contains("cr.room_type = 'normal'"));
      expect(
        sql188,
        contains(
          'REVOKE ALL ON FUNCTION public.has_accepted_chat_relation(UUID) FROM PUBLIC, anon;',
        ),
      );
      expect(
        sql188,
        contains(
          'GRANT EXECUTE ON FUNCTION public.has_accepted_chat_relation(UUID) TO authenticated;',
        ),
      );
    });

    test('probe_protocol_v2_wave1.sql diperbarui ke pending-ditolak 42501 dan probe 188 lengkap', () {
      expect(wave1Probe.contains('03_f4_pending_chat_request_allowed'), isFalse);
      expect(wave1Probe, contains('03_f4_pending_chat_request_denied'));

      expect(probe188, contains('BEGIN;'));
      expect(probe188, contains('ROLLBACK;'));
      expect(probe188, contains('SET LOCAL ROLE authenticated;'));
      expect(probe188, contains('ON CONFLICT (id) DO NOTHING'));

      for (final scenario in const [
        '01_tanpa_relasi_ditolak',
        '02_kontak_satu_arah_ditolak',
        '03_pending_pengirim_ditolak',
        '04_insert_langsung_accepted_ditolak',
        '05_update_status_oleh_pengirim_ditolak',
        '06_terima_rpc_lalu_claim_tepat_satu_otk',
        '07_ruang_langsung_tanpa_dasar_ditolak_tanpa_sisa_baris',
        '08_target_everyone_berhasil',
        '09_sesama_anggota_grup_aktif_berhasil',
        '10_undangan_grup_pending_tidak_memberi_claim',
        '11_terblokir_tetap_ditolak',
        '12_helper_pasangan_arbitrer_ditolak',
        '13_dua_pending_pasangan_sama_ditolak_constraint',
        '14_interleaving_claim_bersamaan_terima_dan_blokir',
      ]) {
        expect(
          probe188,
          contains(scenario),
          reason: 'Skenario wajib tidak ditemukan di probe 188: $scenario',
        );
      }
    });
  });
}
