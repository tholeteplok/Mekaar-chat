import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mekaar_chat/core/utils/error_resolver.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeSupabaseService extends SupabaseService {
  final SupabaseClient _fakeClient;
  final String? _uid;

  _FakeSupabaseService(this._fakeClient, {String? uid}) : _uid = uid;

  @override
  SupabaseClient get client => _fakeClient;

  @override
  String? get currentUserId => _uid;
}

SupabaseClient _mockClient(
  Future<http.Response> Function(http.Request request) handler,
) {
  final client = SupabaseClient(
    'https://example.supabase.co',
    'anon-test-key',
    authOptions: const AuthClientOptions(autoRefreshToken: false),
    httpClient: MockClient(handler),
  );
  addTearDown(client.dispose);
  return client;
}

void main() {
  const meId = '00000000-0000-0000-0000-000000000011';
  const peerId = '00000000-0000-0000-0000-000000000022';

  group('Brief: Pensiun fallback createRoom + migrasi 192 + error ramah', () {
    test('create_room_rpc_hilang_tidak_insert_langsung', () async {
      final insertHits = <String>[];
      var mode = 'success';

      final client = _mockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/chat_rooms') ||
            path.endsWith('/room_participants') ||
            path.endsWith('/user_contacts')) {
          insertHits.add('${request.method} $path');
          return http.Response(
            '[]',
            200,
            headers: {'content-type': 'application/json'},
            request: request,
          );
        }

        if (path.endsWith('/rpc/get_or_create_direct_room')) {
          switch (mode) {
            case 'success':
              return http.Response(
                jsonEncode('dm-room-ok'),
                200,
                headers: {'content-type': 'application/json'},
                request: request,
              );
            case '42501':
              return http.Response(
                jsonEncode({
                  'code': '42501',
                  'message':
                      'Tidak diizinkan membuat ruang obrolan langsung tanpa persetujuan penerima atau relasi sah',
                }),
                403,
                headers: {'content-type': 'application/json'},
                request: request,
              );
            case 'PGRST202':
              return http.Response(
                jsonEncode({
                  'code': 'PGRST202',
                  'message': 'Could not find the function',
                }),
                404,
                headers: {'content-type': 'application/json'},
                request: request,
              );
            case '42883':
              return http.Response(
                jsonEncode({
                  'code': '42883',
                  'message': 'function does not exist',
                }),
                400,
                headers: {'content-type': 'application/json'},
                request: request,
              );
            case 'empty':
              return http.Response(
                jsonEncode(''),
                200,
                headers: {'content-type': 'application/json'},
                request: request,
              );
            case 'network':
              throw const SocketException('Offline');
          }
        }
        return http.Response(
          '[]',
          200,
          headers: {'content-type': 'application/json'},
          request: request,
        );
      });

      final repo = ChatRepository(_FakeSupabaseService(client, uid: meId));

      // Sukses
      mode = 'success';
      expect(await repo.createRoom(peerId, 'normal'), 'dm-room-ok');
      expect(insertHits, isEmpty);

      // Penolakan gerbang 42501 -> interleaving: ditolak lalu setelah diterima sukses
      mode = '42501';
      await expectLater(
        () => repo.createRoom(peerId, 'normal'),
        throwsA(isA<PostgrestException>().having((e) => e.code, 'code', '42501')),
      );
      expect(insertHits, isEmpty);

      mode = 'success';
      expect(await repo.createRoom(peerId, 'normal'), 'dm-room-ok');
      expect(insertHits, isEmpty);

      // RPC hilang PGRST202 & 42883 -> wajib melempar, nol insert
      for (final code in const ['PGRST202', '42883']) {
        mode = code;
        await expectLater(
          () => repo.createRoom(peerId, 'normal'),
          throwsA(isA<PostgrestException>().having((e) => e.code, 'code', code)),
        );
        expect(insertHits, isEmpty, reason: 'code=$code');
      }

      // Respons kosong -> StateError, nol insert
      mode = 'empty';
      await expectLater(
        () => repo.createRoom(peerId, 'normal'),
        throwsA(isA<StateError>()),
      );
      expect(insertHits, isEmpty);

      // Error jaringan -> SocketException, nol insert
      mode = 'network';
      await expectLater(
        () => repo.createRoom(peerId, 'normal'),
        throwsA(isA<SocketException>()),
      );
      expect(insertHits, isEmpty);
    });

    test('error_42501_gerbang_tampil_ramah_tiga_permukaan', () {
      const gateErr = PostgrestException(
        code: '42501',
        message:
            'Tidak diizinkan membuat ruang obrolan langsung tanpa persetujuan penerima atau relasi sah',
      );
      final resolved = ErrorResolver.resolve(gateErr);
      expect(
        resolved,
        'Penerima perlu menyetujui undangan chat terlebih dahulu sebelum obrolan dapat dimulai.',
      );

      for (final path in const [
        'lib/features/chat/screens/new_chat_screen.dart',
        'lib/features/chat/screens/contact_list_screen.dart',
        'lib/features/chat/widgets/add_contact_sheet.dart',
      ]) {
        final content = File(path).readAsStringSync();
        expect(content, contains('ErrorResolver.resolve(e)'), reason: path);
        expect(content.contains('Gagal membuka obrolan: \$e'), isFalse, reason: path);
        expect(content.contains('Gagal membuat chat: \$e'), isFalse, reason: path);
      }
    });

    test('rate_limit_42501_tidak_salah_klasifikasi', () {
      const rateLimitErr = PostgrestException(
        code: '42501',
        message: 'Terlalu banyak permintaan. Coba lagi nanti.',
      );
      final resolved = ErrorResolver.resolve(rateLimitErr);
      expect(resolved, isNot(contains('menyetujui undangan chat')));
      expect(resolved, contains('[ERR_SERVER_DATA]'));
    });

    test('kriteria_mesin_struktural_lib_dan_migrasi_192', () {
      final libFiles = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'));

      final insertRoomsRe = RegExp(r"\.from\('chat_rooms'\)\s*\.insert\(", multiLine: true);
      final insertPartsRe = RegExp(r"\.from\('room_participants'\)\s*\.insert\(", multiLine: true);

      for (final file in libFiles) {
        final content = file.readAsStringSync();
        expect(content.contains('_createRoomFallback'), isFalse, reason: file.path);
        expect(insertRoomsRe.hasMatch(content), isFalse, reason: file.path);
        expect(insertPartsRe.hasMatch(content), isFalse, reason: file.path);
        expect(content.contains('Gagal membuka obrolan: \$e'), isFalse, reason: file.path);
        expect(content.contains('Gagal membuat chat: \$e'), isFalse, reason: file.path);
      }

      final mig192 = File(
        'supabase/migrations/192_revoke_direct_insert_chat_rooms_and_participants.sql',
      ).readAsStringSync();
      expect(mig192, isNot(matches(RegExp(r'CREATE\s+POLICY[\s\S]*?FOR\s+INSERT', caseSensitive: false))));
      expect(mig192, contains('REVOKE INSERT ON TABLE public.chat_rooms FROM PUBLIC, anon, authenticated;'));
      expect(mig192, contains('REVOKE INSERT ON TABLE public.room_participants FROM PUBLIC, anon, authenticated;'));
    });
  });
}
