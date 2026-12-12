import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/strings.dart';
import 'package:mekaar_chat/core/storage/mekaar_secure_storage.dart';
import 'package:mekaar_chat/core/utils/error_resolver.dart';
import 'package:mekaar_chat/core/widgets/mekaar_dialog.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeFunctionsClient extends Fake implements FunctionsClient {
  Future<FunctionResponse> Function(String name, Object? body)? handler;

  @override
  Future<FunctionResponse> invoke(
    String functionName, {
    Map<String, String>? headers,
    Object? body,
    Iterable<MultipartFile>? files,
    Map<String, dynamic>? queryParameters,
    HttpMethod method = HttpMethod.post,
    String? region,
    Future<void>? abortSignal,
  }) async {
    if (handler != null) {
      return handler!(functionName, body);
    }
    return FunctionResponse(status: 200, data: {'deleted': true});
  }
}

class _FakeGoTrueClient extends Fake implements GoTrueClient {
  int signOutCount = 0;

  @override
  Future<void> signOut({SignOutScope scope = SignOutScope.local}) async {
    signOutCount++;
  }
}

class _FakeSupabaseClient extends Fake implements SupabaseClient {
  final _FakeFunctionsClient fakeFunctions = _FakeFunctionsClient();
  final _FakeGoTrueClient fakeAuth = _FakeGoTrueClient();

  @override
  FunctionsClient get functions => fakeFunctions;

  @override
  GoTrueClient get auth => fakeAuth;
}

class _FakeSupabaseService extends Fake implements SupabaseService {
  final _FakeSupabaseClient _client;
  final String _uid;

  _FakeSupabaseService(this._client, {String uid = 'user_wave2_1'}) : _uid = uid;

  @override
  String? get currentUserId => _uid;

  @override
  SupabaseClient get client => _client;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Gelombang 2 — Migration 144 & Edge Function delete-account Contracts', () {
    test('HA-01/03/05/06/07/09/10 & AP-06: Kontrak SQL Migration 144 lengkap dan aman', () {
      final sql = File(
        'supabase/migrations/144_harden_account_deletion_and_fk_semantics.sql',
      ).readAsStringSync();

      // 6 FK pemblokir + pelestarian user_reports
      expect(sql, contains('ALTER TABLE public.messages ALTER COLUMN sender_id DROP NOT NULL'));
      expect(sql, contains('ADD CONSTRAINT messages_sender_id_fkey'));
      expect(sql, contains('ADD CONSTRAINT chat_rooms_created_by_fkey'));
      expect(sql, contains('ADD CONSTRAINT room_participants_invited_by_fkey'));
      expect(sql, contains('ADD CONSTRAINT sos_sessions_guardian_id_fkey'));
      expect(sql, contains('ALTER TABLE public.user_reports ALTER COLUMN reporter_id DROP NOT NULL'));
      expect(sql, contains('ADD CONSTRAINT user_reports_reported_user_id_fkey'));
      expect(sql, contains("WHERE c.conrelid = 'public.admin_audit_logs'::regclass"));

      // Concurrency lock, suspended, SOS aktif, tombstone 30 hari, grup succession, reactions
      expect(sql, contains('CREATE OR REPLACE FUNCTION public.delete_account_atomic(p_user_id UUID)'));
      expect(sql, contains('FOR UPDATE'));
      expect(sql, contains('LEGAL_HOLD_BLOCKED'));
      expect(sql, contains('ACCOUNT_SUSPENDED'));
      expect(sql, contains('ACTIVE_SOS_BLOCKED'));
      expect(sql, contains('CREATE TABLE IF NOT EXISTS public.deleted_username_tombstones'));
      expect(sql, contains("INTERVAL '30 days'"));
      expect(sql, contains('guard_tombstoned_username'));
      expect(sql, contains('is_username_available'));
      expect(sql, contains("CASE WHEN role = 'admin' THEN 0 ELSE 1 END"));
      expect(sql, contains('DELETE FROM public.auth_attempts'));
      expect(sql, contains('DELETE FROM public.auth_resolve_attempts'));

      // Pencabutan akses langsung RPC hapus akun dari authenticated
      expect(
        sql,
        contains('REVOKE ALL ON FUNCTION public.delete_account_atomic(UUID) FROM PUBLIC, anon, authenticated'),
      );
      expect(
        sql,
        contains('REVOKE ALL ON FUNCTION public.delete_my_account() FROM PUBLIC, anon, authenticated'),
      );
      expect(sql, isNot(contains('WHEN undefined_column')));
    });

    test('HA-03/HA-04: Edge Function delete-account memverifikasi password server, bebas # komentar, & bersihkan avatars', () {
      final ts = File('supabase/functions/delete-account/index.ts').readAsStringSync();

      // Wajib bebas komentar `#` agar Deno bundler tidak gagal (guard P1)
      final lines = ts.split('\n');
      for (final line in lines) {
        expect(
          line.trimLeft().startsWith('#'),
          isFalse,
          reason: 'Komentar # tidak boleh dipakai di Deno TS: $line',
        );
      }

      expect(ts, contains('signInWithPassword'));
      expect(ts, contains('delete_account_atomic'));
      expect(ts, contains('.from("avatars")'));
      expect(ts, contains('!name.startsWith("group_")'));
      expect(ts, contains('.remove(pathsToRemove)'));
      expect(ts, contains('INVALID_PASSWORD'));
      expect(ts, contains('LEGAL_HOLD_BLOCKED'));
      expect(ts, isNot(contains('ACCOUNT_SUSPENDED')));
      expect(ts, contains('ACTIVE_SOS_BLOCKED'));
    });
  });

  group('Gelombang 2 — Client Fail-Closed Wipe, Parser Pesan Terhapus, & ErrorResolver', () {
    test('HA-05: Message.fromJson menangani sender_id null menjadi isFromDeletedUser tanpa crash', () {
      final now = DateTime.utc(2026, 12, 10, 13, 0);
      final msg = Message.fromJson({
        'id': 'm-deleted-sender',
        'room_id': 'room-1',
        'sender_id': null,
        'content': 'Halo sebelum akun dihapus',
        'msg_type': 'text',
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });

      expect(msg.senderId, equals(''));
      expect(msg.isFromDeletedUser, isTrue);
    });

    test('HA-01/03/09: ErrorResolver memetakan kode penolakan hapus akun ke pesan Indonesia yang jelas', () {
      expect(
        ErrorResolver.resolve(Exception('LEGAL_HOLD_BLOCKED: blocked')),
        contains('Legal Hold'),
      );
      expect(
        ErrorResolver.resolve(Exception('INVALID_PASSWORD: wrong')),
        contains('Kata sandi'),
      );
      expect(
        ErrorResolver.resolve(Exception('ACCOUNT_SUSPENDED: suspended')),
        contains('penangguhan'),
      );
      expect(
        ErrorResolver.resolve(Exception('ACTIVE_SOS_BLOCKED: sos active')),
        contains('SOS darurat aktif'),
      );
    });

    test('HA-08: deleteAccount membersihkan secure storage (PIN + E2EE X25519 + Ed25519 + lockout) & SharedPreferences saat server sukses', () async {
      FlutterSecureStorage.setMockInitialValues({
        'pin_hash': 'h1',
        'duress_pin_hash': 'h2',
        'decoy_pin_hash': 'h3',
        'pin_attempts': '2',
        'pin_locked_until': '2026-12-10T14:00:00Z',
        'mekaar_vault_failed_attempts': '3',
        'mekaar_vault_locked_until': '2026-12-10T14:00:00Z',
        'e2ee_identity_private_v1_user_wave2_1': 'priv_seed_b64',
        'e2ee_ed25519_identity_seed_v1_user_wave2_1': 'ed_seed_b64',
      });

      SharedPreferences.setMockInitialValues({
        'last_local_auth_user_id': 'user_wave2_1',
        'cached_profile_user_wave2_1': '{"id":"user_wave2_1"}',
        'has_pin_set_user_wave2_1': true,
        'has_pin_set': true,
        'e2ee_key_trust_user_wave2_1_peer1': '{}',
        'pinned_rooms_user_wave2_1_master': ['r1'],
        'mekaar_vault_slot_name_1': 'Pribadi',
        'mekaar_vault_active_slots_list': ['1'],
        'mekaar_vault_pin_lock_enabled': true,
      });

      final client = _FakeSupabaseClient();
      final repo = AuthRepository(_FakeSupabaseService(client));

      await repo.deleteAccount(password: 'MyValidPass123!');

      // Seluruh kunci sensitif di secure storage harus terhapus
      final storage = MekaarSecureStorage.instance;
      expect(await storage.read(key: 'pin_hash'), isNull);
      expect(await storage.read(key: 'duress_pin_hash'), isNull);
      expect(await storage.read(key: 'decoy_pin_hash'), isNull);
      expect(await storage.read(key: 'pin_attempts'), isNull);
      expect(await storage.read(key: 'pin_locked_until'), isNull);
      expect(await storage.read(key: 'mekaar_vault_failed_attempts'), isNull);
      expect(await storage.read(key: 'mekaar_vault_locked_until'), isNull);
      expect(
        await storage.read(key: 'e2ee_identity_private_v1_user_wave2_1'),
        isNull,
      );
      expect(
        await storage.read(key: 'e2ee_ed25519_identity_seed_v1_user_wave2_1'),
        isNull,
      );

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('cached_profile_user_wave2_1'), isNull);
      expect(prefs.getBool('has_pin_set'), isNull);
      expect(prefs.getString('mekaar_vault_slot_name_1'), isNull);
      expect(prefs.getStringList('mekaar_vault_active_slots_list'), isNull);
    });

    test('HA-03 fail-closed: INVALID_PASSWORD mempertahankan seluruh kunci lokal dan prefs', () async {
      SharedPreferences.setMockInitialValues({
        'last_local_auth_user_id': 'user_wave2_1',
        'cached_profile_user_wave2_1': '{"id":"user_wave2_1"}',
      });
      final client = _FakeSupabaseClient();
      client.fakeFunctions.handler = (_, _) async {
        throw const FunctionException(
          status: 403,
          details: {
            'code': 'INVALID_PASSWORD',
            'error': 'Kata sandi salah.',
          },
        );
      };

      final repo = AuthRepository(_FakeSupabaseService(client));
      await expectLater(
        () => repo.deleteAccount(password: 'WrongPass!'),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('INVALID_PASSWORD'),
          ),
        ),
      );

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('cached_profile_user_wave2_1'), isNotNull);
    });

    testWidgets('HA-03 & T-E1-1 UI: MekaarDialog.showPasswordPrompt memvalidasi kata sandi & copy privasi konfirmasi jujur', (tester) async {
      expect(
        MekaarCopy.deleteAccountConfirmMessage,
        contains('Pesan yang Anda kirim akan dihapus dari server Mekaar'),
      );
      expect(
        MekaarCopy.deleteAccountConfirmMessage,
        contains('keperluan hukum'),
      );
      expect(
        MekaarCopy.deleteAccountConfirmMessage,
        isNot(contains('Pengguna Terhapus')),
      );

      String? capturedPassword;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () async {
                  capturedPassword = await MekaarDialog.showPasswordPrompt(
                    context: ctx,
                    title: MekaarCopy.deleteAccountPasswordTitle,
                    message: MekaarCopy.deleteAccountPasswordMessage,
                    hintText: MekaarCopy.deleteAccountPasswordHint,
                    confirmLabel: MekaarCopy.deleteAccountPasswordAction,
                  );
                },
                child: const Text('Buka Prompt'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Buka Prompt'));
      await tester.pumpAndSettle();

      // Kosong -> harus menampilkan pesan validasi, tidak menutup dialog
      await tester.tap(find.text(MekaarCopy.deleteAccountPasswordAction));
      await tester.pumpAndSettle();
      expect(find.text('Kata sandi wajib diisi.'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'PassRahasia!9');
      await tester.tap(find.text(MekaarCopy.deleteAccountPasswordAction));
      await tester.pumpAndSettle();

      expect(capturedPassword, equals('PassRahasia!9'));
    });
  });
}
