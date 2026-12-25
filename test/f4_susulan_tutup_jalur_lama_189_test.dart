import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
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

/// Menggunakan implementasi nyata `ChatRepository.createRoom`, hanya menyadap `sendMessage`
/// untuk memverifikasi distribusi SKDM tanpa koneksi Supabase live.
class _SkdmCreateRoomSpyRepo extends ChatRepository {
  final List<Map<String, dynamic>> sentMessages = [];
  final String senderId;
  final DateTime fixedTimestamp;

  _SkdmCreateRoomSpyRepo(
    super.supabaseService, {
    required this.senderId,
    required this.fixedTimestamp,
  });

  @override
  Future<Message> sendMessage(
    String roomId,
    String content, {
    String? mediaUrl,
    MessageType type = MessageType.text,
    bool isViewOnce = false,
    String? replyToId,
    DateTime? autoDeleteAt,
    bool isGroup = false,
    bool isForwarded = false,
  }) async {
    sentMessages.add({
      'roomId': roomId,
      'content': content,
      'type': type,
      'isGroup': isGroup,
    });
    return Message(
      id: 'skdm-msg-${sentMessages.length}',
      roomId: roomId,
      senderId: senderId,
      content: content,
      type: type,
      createdAt: fixedTimestamp,
      updatedAt: fixedTimestamp,
    );
  }
}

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

String _extractDartMethodBody(String source, String methodSignature) {
  final start = source.indexOf(methodSignature);
  expect(
    start,
    greaterThanOrEqualTo(0),
    reason: 'Metode tidak ditemukan: $methodSignature',
  );
  final asyncIdx = source.indexOf(') async {', start + methodSignature.length);
  expect(asyncIdx, greaterThan(start));
  final bodyStart = source.indexOf('{', asyncIdx);
  expect(bodyStart, greaterThan(asyncIdx));
  var depth = 0;
  for (var i = bodyStart; i < source.length; i++) {
    final ch = source[i];
    if (ch == '{') depth++;
    if (ch == '}') {
      depth--;
      if (depth == 0) {
        return source.substring(bodyStart, i + 1);
      }
    }
  }
  fail('Kurung kurawal metode tidak tertutup: $methodSignature');
}

/// Evaluasi model keputusan gerbang `get_or_create_direct_room` (migrasi 188 + 189).
bool _evaluateDirectRoomGate({
  required String roomType,
  required String targetMode,
  required bool isBlocked,
  required bool hasExistingRoom,
  required bool isBilateralContact,
  required bool hasAcceptedRequest,
  required bool isActiveGuardian,
  required bool isActiveGroupCoMember,
  required bool hasPendingGroupInvite,
  required bool isExitedGroupMember,
}) {
  if (isBlocked) return false;
  if (hasExistingRoom) return true;
  if (targetMode == 'everyone') return true;
  if (isBilateralContact) return true;
  if (hasAcceptedRequest) return true;
  if (roomType == 'guardian' && isActiveGuardian) return true;
  if (roomType == 'normal' && isActiveGroupCoMember) return true;
  // Undangan grup pending dan anggota yang sudah keluar tidak memberi dasar apa pun.
  assert(!hasPendingGroupInvite || !isActiveGroupCoMember);
  assert(!isExitedGroupMember || !isActiveGroupCoMember);
  return false;
}

/// Evaluasi kebijakan RLS DELETE `chat_requests_delete_sender_pending` (migrasi 189).
bool _evaluateChatRequestDeletePolicy({
  required String actor,
  required String status,
}) {
  return actor == 'sender' && status == 'pending';
}

SupabaseClient _createMockSupabaseClient(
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
  final fixedNow = DateTime.parse('2026-12-25T03:00:00Z');
  const meId = '00000000-0000-0000-0000-000000000011';
  const peerId = '00000000-0000-0000-0000-000000000022';

  group('Regresi bernama F-4 susulan (migrasi 189 & ChatRepository.createRoom)', () {
    late String sql188;
    late String sql189;
    late String sql190;
    late String probe188;
    late String probe178;
    late String chatRepoDart;

    setUpAll(() {
      sql188 = File(
        'supabase/migrations/188_harden_f4_bundle_access_and_chat_requests.sql',
      ).readAsStringSync();
      sql189 = File(
        'supabase/migrations/189_close_legacy_direct_room_overload_group_basis_and_delete_policy.sql',
      ).readAsStringSync();
      sql190 = File(
        'supabase/migrations/190_drop_legacy_direct_room_2arg_overload.sql',
      ).readAsStringSync();
      probe188 = File(
        'supabase/probes/probe_f4_relasi_sepihak_188.sql',
      ).readAsStringSync();
      probe178 = File(
        'supabase/probes/probe_bilateral_contacts_178.sql',
      ).readAsStringSync();
      chatRepoDart = File(
        'lib/data/repositories/chat_repository.dart',
      ).readAsStringSync();
    });

    test('overload_dua_argumen_tidak_membuka_relasi_sepihak', () async {
      // Struktural migrasi 189: REVOKE overload 2 argumen dari PUBLIC, anon, authenticated
      final revokeRegex = RegExp(
        r'REVOKE\s+EXECUTE\s+ON\s+FUNCTION\s+public\.get_or_create_direct_room\s*\(\s*UUID\s*,\s*TEXT\s*\)\s+FROM\s+PUBLIC\s*,\s*anon\s*,\s*authenticated\s*;',
        caseSensitive: false,
      );
      expect(revokeRegex.hasMatch(sql189), isTrue);

      // Tidak boleh ada GRANT EXECUTE baru pada overload 2 argumen
      final grant2ArgRegex = RegExp(
        r'GRANT\s+EXECUTE\s+ON\s+FUNCTION\s+public\.get_or_create_direct_room\s*\(\s*UUID\s*,\s*TEXT\s*\)',
        caseSensitive: false,
      );
      expect(grant2ArgRegex.hasMatch(sql189), isFalse);

      // Tidak boleh mengubah badan overload 2 argumen atau mengarahkannya ke 3 argumen
      final create2ArgRegex = RegExp(
        r'CREATE\s+OR\s+REPLACE\s+FUNCTION\s+public\.get_or_create_direct_room\s*\(\s*[^)]*TEXT\s*(?:DEFAULT\s+[^,)]+)?\s*\)',
        caseSensitive: false,
      );
      expect(create2ArgRegex.hasMatch(sql189), isFalse);

      // Struktural migrasi 190: DROP FUNCTION IF EXISTS overload 2 argumen tanpa GRANT/CREATE baru
      final drop2ArgRegex = RegExp(
        r'DROP\s+FUNCTION\s+IF\s+EXISTS\s+public\.get_or_create_direct_room\s*\(\s*UUID\s*,\s*TEXT\s*\)\s*;',
        caseSensitive: false,
      );
      expect(drop2ArgRegex.hasMatch(sql190), isTrue);
      expect(grant2ArgRegex.hasMatch(sql190), isFalse);
      expect(create2ArgRegex.hasMatch(sql190), isFalse);

      // Probe skenario 15 memastikan overload 2 argumen sudah dihapus (tanpa cast ::regprocedure
      // yang akan melempar 42883) dan panggilan 2 argumen ditolak 42501 oleh fungsi 3 argumen
      expect(probe188, contains('15_overload_2_argumen_ditolak_authenticated'));
      expect(probe188, contains('has_function_privilege'));
      expect(
        probe188,
        contains(
          "to_regprocedure('public.get_or_create_direct_room(uuid, text)') IS NULL",
        ),
      );
      expect(
        probe188.contains(
          "'public.get_or_create_direct_room(uuid, text)'::regprocedure",
        ),
        isFalse,
      );

      // Runtime: klien selalu memanggil RPC dengan tepat 3 argumen
      Map<String, dynamic>? rpcBody;
      final client = _createMockSupabaseClient((request) async {
        if (request.url.path.endsWith('/rpc/get_or_create_direct_room')) {
          rpcBody = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode('dm-room-3arg'),
            200,
            headers: {'content-type': 'application/json'},
            request: request,
          );
        }
        return http.Response(
          '[]',
          200,
          headers: {'content-type': 'application/json'},
          request: request,
        );
      });
      final repo = ChatRepository(_FakeSupabaseService(client, uid: meId));
      final roomId = await repo.createRoom(
        peerId,
        'normal',
        screenshotProtectionEnabled: false,
      );
      expect(roomId, 'dm-room-3arg');
      expect(rpcBody, {
        'other_user_id': peerId,
        'requested_room_type': 'normal',
        'p_screenshot_protection': false,
      });
    });

    test('penolakan_42501_create_room_tidak_jatuh_ke_fallback', () async {
      final fallbackHits = <String>[];
      var mode = '42501';

      final client = _createMockSupabaseClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/chat_rooms') || path.endsWith('/room_participants')) {
          fallbackHits.add('${request.method} $path');
          if (path.endsWith('/chat_rooms') && request.method == 'POST') {
            return http.Response(
              jsonEncode({'id': 'fallback-room-id', 'room_type': 'normal'}),
              201,
              headers: {'content-type': 'application/json'},
              request: request,
            );
          }
          return http.Response(
            '[]',
            200,
            headers: {'content-type': 'application/json'},
            request: request,
          );
        }

        if (path.endsWith('/rpc/get_or_create_direct_room')) {
          switch (mode) {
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
            case 'P0002':
              return http.Response(
                jsonEncode({'code': 'P0002', 'message': 'Target user not found'}),
                404,
                headers: {'content-type': 'application/json'},
                request: request,
              );
            case 'empty_string':
              return http.Response(
                jsonEncode(''),
                200,
                headers: {'content-type': 'application/json'},
                request: request,
              );
            case 'null_body':
              return http.Response(
                'null',
                200,
                headers: {'content-type': 'application/json'},
                request: request,
              );
            case 'object_body':
              return http.Response(
                jsonEncode({'unexpected': true}),
                200,
                headers: {'content-type': 'application/json'},
                request: request,
              );
            case 'PGRST202':
              return http.Response(
                jsonEncode({
                  'code': 'PGRST202',
                  'message': 'Could not find the function public.get_or_create_direct_room',
                }),
                404,
                headers: {'content-type': 'application/json'},
                request: request,
              );
            case '42883':
              return http.Response(
                jsonEncode({
                  'code': '42883',
                  'message': 'function public.get_or_create_direct_room does not exist',
                }),
                400,
                headers: {'content-type': 'application/json'},
                request: request,
              );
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

      // 1. Penolakan 42501 wajib diteruskan tanpa fallback
      mode = '42501';
      await expectLater(
        () => repo.createRoom(peerId, 'normal'),
        throwsA(
          isA<PostgrestException>().having((e) => e.code, 'code', '42501'),
        ),
      );
      expect(fallbackHits, isEmpty);

      // 2. Error RPC lain (P0002) wajib diteruskan tanpa fallback
      mode = 'P0002';
      await expectLater(
        () => repo.createRoom(peerId, 'normal'),
        throwsA(
          isA<PostgrestException>().having((e) => e.code, 'code', 'P0002'),
        ),
      );
      expect(fallbackHits, isEmpty);

      // 3. Respons RPC kosong / bukan String wajib throw StateError tanpa fallback
      for (final invalidMode in const ['empty_string', 'null_body', 'object_body']) {
        mode = invalidMode;
        await expectLater(
          () => repo.createRoom(peerId, 'normal'),
          throwsA(isA<StateError>()),
          reason: 'mode=$invalidMode tidak boleh jatuh ke fallback',
        );
        expect(fallbackHits, isEmpty, reason: 'mode=$invalidMode');
      }

      // 4. Hanya PGRST202 dan 42883 yang boleh menjalankan _createRoomFallback
      for (final missingCode in const ['PGRST202', '42883']) {
        fallbackHits.clear();
        mode = missingCode;
        final created = await repo.createRoom(peerId, 'normal');
        expect(created, 'fallback-room-id', reason: 'code=$missingCode');
        expect(
          fallbackHits.any((h) => h.startsWith('POST ') && h.endsWith('/chat_rooms')),
          isTrue,
          reason: 'code=$missingCode harus masuk fallback',
        );
      }
    });

    test('skdm_anggota_grup_non_kontak_tetap_berhasil_tanpa_fallback', () async {
      const groupId = 'group-skdm-189';
      var allowGroupDm = true;
      var rpcCalls = 0;
      Map<String, dynamic>? lastRpcParams;
      final fallbackHits = <String>[];

      final client = _createMockSupabaseClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/chat_rooms') || path.endsWith('/room_participants')) {
          fallbackHits.add('${request.method} $path');
          return http.Response(
            '[]',
            200,
            headers: {'content-type': 'application/json'},
            request: request,
          );
        }
        if (path.endsWith('/profiles') && request.method == 'PATCH') {
          return http.Response(
            jsonEncode([
              {'id': meId},
            ]),
            200,
            headers: {'content-type': 'application/json'},
            request: request,
          );
        }
        if (path.endsWith('/public_profiles')) {
          return http.Response(
            'null',
            200,
            headers: {'content-type': 'application/json'},
            request: request,
          );
        }
        if (path.endsWith('/rpc/get_or_create_direct_room')) {
          rpcCalls++;
          lastRpcParams = jsonDecode(request.body) as Map<String, dynamic>;
          if (allowGroupDm) {
            return http.Response(
              jsonEncode('dm-group-skdm-1'),
              200,
              headers: {'content-type': 'application/json'},
              request: request,
            );
          }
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
        }
        return http.Response(
          '[]',
          200,
          headers: {'content-type': 'application/json'},
          request: request,
        );
      });

      final fakeSupabase = _FakeSupabaseService(client, uid: meId);
      final spyRepo = _SkdmCreateRoomSpyRepo(
        fakeSupabase,
        senderId: meId,
        fixedTimestamp: fixedNow,
      );
      final store = InMemorySenderKeyStore();
      final keyPair = await Ed25519().newKeyPairFromSeed(List<int>.filled(32, 9));
      final e2ee = GroupE2eeService(
        store: store,
        initialIdentityKeyPair: keyPair,
      );
      final distributor = GroupKeyDistributionService(
        groupE2eeService: e2ee,
        chatRepository: spyRepo,
        senderKeyStore: store,
        supabaseService: fakeSupabase,
        membershipVerifier: (_, _, _) async => true,
      );

      // Sesama anggota grup aktif non-kontak -> RPC 3 arg berhasil, nol fallback
      await distributor.distributeSenderKeyToGroupMembers(
        groupId: groupId,
        currentUserId: meId,
        memberUserIds: [meId, peerId],
      );
      expect(rpcCalls, 1);
      expect(lastRpcParams, {
        'other_user_id': peerId,
        'requested_room_type': 'normal',
        'p_screenshot_protection': true,
      });
      expect(spyRepo.sentMessages, hasLength(1));
      expect(spyRepo.sentMessages.single['roomId'], 'dm-group-skdm-1');
      expect(spyRepo.sentMessages.single['type'], MessageType.system);
      expect(spyRepo.sentMessages.single['isGroup'], isFalse);
      expect(fallbackHits, isEmpty);

      // Bila ditolak 42501 (mis. undangan pending / sudah dikeluarkan) -> tidak fallback, tidak kirim SKDM
      allowGroupDm = false;
      spyRepo.sentMessages.clear();
      await distributor.distributeSenderKeyToGroupMembers(
        groupId: 'group-skdm-rejected',
        currentUserId: meId,
        memberUserIds: [meId, peerId],
      );
      expect(rpcCalls, 2);
      expect(spyRepo.sentMessages, isEmpty);
      expect(fallbackHits, isEmpty);
    });

    test('struktural migrasi 189 menjaga seluruh gerbang 188, kebijakan DELETE, probe, dan grep klien', () {
      // 1. Diff struktural get_or_create_direct_room 3 argumen (188 -> 189)
      final body188 = _extractFunctionBody(
        sql188,
        'CREATE OR REPLACE FUNCTION public.get_or_create_direct_room(',
      );
      final body189 = _extractFunctionBody(
        sql189,
        'CREATE OR REPLACE FUNCTION public.get_or_create_direct_room(',
      );

      final markers = [
        'p.chat_invitation_mode',
        'FROM public.user_blocks ub',
        'IF existing_room_id IS NOT NULL THEN',
        "v_target_mode = 'everyone'",
        'JOIN public.user_contacts uc_ba',
        "cr.status = 'accepted'",
        "ELSIF requested_room_type = 'guardian' AND EXISTS (",
        "ELSIF requested_room_type = 'normal' THEN",
        'IF NOT v_has_valid_basis THEN',
        'INSERT INTO public.chat_rooms',
        'INSERT INTO public.room_participants',
        'INSERT INTO public.user_contacts',
      ];
      var lastIdx = -1;
      for (final m in markers) {
        final idx = body189.indexOf(m);
        expect(idx, greaterThan(lastIdx), reason: 'Urutan gerbang salah pada: $m');
        lastIdx = idx;
      }

      // Pastikan cabang baru khusus grup aktif dengan FOR SHARE
      final grpStart = body189.indexOf("ELSIF requested_room_type = 'normal' THEN");
      final gateEnd = body189.indexOf('IF NOT v_has_valid_basis THEN');
      final grpBranch = body189.substring(grpStart, gateEnd);
      expect(grpBranch, contains('rp_a.deleted_at IS NULL'));
      expect(grpBranch, contains('rp_b.deleted_at IS NULL'));
      expect(grpBranch, contains("grp.room_type = 'group'"));
      expect(grpBranch, contains('FOR SHARE OF rp_a, rp_b'));

      // Pastikan seluruh gerbang 188 sebelum cabang baru dan sesudahnya tetap identik
      final split188 = body188.indexOf('  END IF;\n\n  IF NOT v_has_valid_basis THEN');
      expect(split188, greaterThan(0));
      final prefix188 = body188.substring(0, split188);
      final suffix188 = body188.substring(split188);
      expect(body189.startsWith(prefix188), isTrue);
      expect(body189.endsWith(suffix188), isTrue);

      // 2. Kebijakan RLS DELETE chat_requests sender-only pending
      expect(sql189, contains('GRANT DELETE ON TABLE public.chat_requests TO authenticated;'));
      final policyStart = sql189.indexOf(
        'CREATE POLICY chat_requests_delete_sender_pending ON public.chat_requests',
      );
      expect(policyStart, greaterThanOrEqualTo(0));
      final policyEnd = sql189.indexOf(';', policyStart);
      final deletePolicy = sql189.substring(policyStart, policyEnd + 1);
      expect(deletePolicy, contains('FOR DELETE TO authenticated'));
      expect(deletePolicy, contains('sender_id = auth.uid()'));
      expect(deletePolicy, contains("status = 'pending'"));
      expect(deletePolicy.contains('receiver_id = auth.uid()'), isFalse);

      // 3. Grep klien: createRoom tanpa catch (_) dan fallback hanya dari PGRST202/42883
      final createRoomBody = _extractDartMethodBody(
        chatRepoDart,
        'Future<String> createRoom(',
      );
      expect(createRoomBody.contains('catch (_)'), isFalse);
      expect(createRoomBody, contains('on PostgrestException catch (e)'));
      expect(createRoomBody, contains("e.code == 'PGRST202' || e.code == '42883'"));
      expect(
        RegExp(r'_createRoomFallback\(').allMatches(createRoomBody),
        hasLength(1),
      );
      final fallbackGuardIdx = createRoomBody.indexOf("e.code == 'PGRST202' || e.code == '42883'");
      final fallbackCallIdx = createRoomBody.indexOf('_createRoomFallback(');
      expect(fallbackCallIdx, greaterThan(fallbackGuardIdx));

      // Seluruh insert chat_rooms di lib/ hanya di _createRoomFallback
      final fallbackBody = _extractDartMethodBody(
        chatRepoDart,
        'Future<String> _createRoomFallback(',
      );
      expect(fallbackBody, contains(".from('chat_rooms')"));
      expect(fallbackBody, contains(".insert({'room_type': type})"));

      final libFiles = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'));
      final chatRoomsInsertRegex = RegExp(
        r"\.from\('chat_rooms'\)\s*\.insert\(",
        multiLine: true,
      );
      final insertFiles = <String>[];
      var totalMatches = 0;
      for (final file in libFiles) {
        final content = file.readAsStringSync();
        final matches = chatRoomsInsertRegex.allMatches(content).toList();
        if (matches.isNotEmpty) {
          insertFiles.add(file.path.replaceAll('\\', '/'));
          totalMatches += matches.length;
        }
      }
      expect(insertFiles, ['lib/data/repositories/chat_repository.dart']);
      expect(totalMatches, 1);

      // 4. Probe F-4 (skenario 01-19 lengkap, BEGIN...ROLLBACK, panduan C)
      expect(probe188, contains('BEGIN;'));
      expect(probe188, contains('ROLLBACK;'));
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
        '15_overload_2_argumen_ditolak_authenticated',
        '16_sesama_anggota_grup_aktif_direct_room_berhasil',
        '17_undangan_grup_pending_direct_room_ditolak',
        '18_anggota_grup_keluar_direct_room_ditolak',
        '19_delete_chat_requests_matrix_tiga_aktor',
        'C. Kick anggota grup vs get_or_create_direct_room',
      ]) {
        expect(probe188, contains(scenario), reason: 'Kurang di probe 188: $scenario');
      }

      // 5. Probe 178 skenario 05 memiliki fixture dasar sah tanpa mengubah assertion
      final s05Idx = probe178.indexOf('-- 05: get_or_create_direct_room');
      final rpc05Idx = probe178.indexOf('public.get_or_create_direct_room(v_outsider', s05Idx);
      expect(s05Idx, greaterThanOrEqualTo(0));
      expect(rpc05Idx, greaterThan(s05Idx));
      final s05Fixture = probe178.substring(s05Idx, rpc05Idx);
      expect(s05Fixture, contains("SET chat_invitation_mode = 'everyone'"));
      expect(s05Fixture, contains('WHERE id = v_outsider'));
      expect(probe178, contains('v_room_id IS NOT NULL AND v_count = 2'));
    });

    test('matriks dasar sah ruang langsung, interleaving kick anggota, dan matriks DELETE chat_requests', () {
      // Matriks 8 sel dasar sah x (normal, guardian)
      final directRoomMatrix = <({
        String name,
        String targetMode,
        bool isBlocked,
        bool isBilateral,
        bool isAccepted,
        bool isGuardian,
        bool isGroupActive,
        bool isGroupPending,
        bool isGroupExited,
        bool expectNormal,
        bool expectGuardian,
      })>[
        (
          name: 'everyone',
          targetMode: 'everyone',
          isBlocked: false,
          isBilateral: false,
          isAccepted: false,
          isGuardian: false,
          isGroupActive: false,
          isGroupPending: false,
          isGroupExited: false,
          expectNormal: true,
          expectGuardian: true,
        ),
        (
          name: 'bilateral',
          targetMode: 'approved_only',
          isBlocked: false,
          isBilateral: true,
          isAccepted: false,
          isGuardian: false,
          isGroupActive: false,
          isGroupPending: false,
          isGroupExited: false,
          expectNormal: true,
          expectGuardian: true,
        ),
        (
          name: 'accepted',
          targetMode: 'approved_only',
          isBlocked: false,
          isBilateral: false,
          isAccepted: true,
          isGuardian: false,
          isGroupActive: false,
          isGroupPending: false,
          isGroupExited: false,
          expectNormal: true,
          expectGuardian: true,
        ),
        (
          name: 'guardian_aktif',
          targetMode: 'approved_only',
          isBlocked: false,
          isBilateral: false,
          isAccepted: false,
          isGuardian: true,
          isGroupActive: false,
          isGroupPending: false,
          isGroupExited: false,
          expectNormal: false,
          expectGuardian: true,
        ),
        (
          name: 'sesama_grup_aktif',
          targetMode: 'approved_only',
          isBlocked: false,
          isBilateral: false,
          isAccepted: false,
          isGuardian: false,
          isGroupActive: true,
          isGroupPending: false,
          isGroupExited: false,
          expectNormal: true,
          expectGuardian: false,
        ),
        (
          name: 'pending_grup',
          targetMode: 'approved_only',
          isBlocked: false,
          isBilateral: false,
          isAccepted: false,
          isGuardian: false,
          isGroupActive: false,
          isGroupPending: true,
          isGroupExited: false,
          expectNormal: false,
          expectGuardian: false,
        ),
        (
          name: 'anggota_keluar',
          targetMode: 'approved_only',
          isBlocked: false,
          isBilateral: false,
          isAccepted: false,
          isGuardian: false,
          isGroupActive: false,
          isGroupPending: false,
          isGroupExited: true,
          expectNormal: false,
          expectGuardian: false,
        ),
        (
          name: 'terblokir',
          targetMode: 'everyone',
          isBlocked: true,
          isBilateral: true,
          isAccepted: true,
          isGuardian: true,
          isGroupActive: true,
          isGroupPending: false,
          isGroupExited: false,
          expectNormal: false,
          expectGuardian: false,
        ),
      ];

      for (final cell in directRoomMatrix) {
        expect(
          _evaluateDirectRoomGate(
            roomType: 'normal',
            targetMode: cell.targetMode,
            isBlocked: cell.isBlocked,
            hasExistingRoom: false,
            isBilateralContact: cell.isBilateral,
            hasAcceptedRequest: cell.isAccepted,
            isActiveGuardian: cell.isGuardian,
            isActiveGroupCoMember: cell.isGroupActive,
            hasPendingGroupInvite: cell.isGroupPending,
            isExitedGroupMember: cell.isGroupExited,
          ),
          cell.expectNormal,
          reason: 'normal gagal pada sel ${cell.name}',
        );
        expect(
          _evaluateDirectRoomGate(
            roomType: 'guardian',
            targetMode: cell.targetMode,
            isBlocked: cell.isBlocked,
            hasExistingRoom: false,
            isBilateralContact: cell.isBilateral,
            hasAcceptedRequest: cell.isAccepted,
            isActiveGuardian: cell.isGuardian,
            isActiveGroupCoMember: cell.isGroupActive,
            hasPendingGroupInvite: cell.isGroupPending,
            isExitedGroupMember: cell.isGroupExited,
          ),
          cell.expectGuardian,
          reason: 'guardian gagal pada sel ${cell.name}',
        );
      }

      // Interleaving: anggota dikeluarkan di antara cek dan insert room -> ditolak untuk room baru, room lama tetap boleh
      expect(
        _evaluateDirectRoomGate(
          roomType: 'normal',
          targetMode: 'approved_only',
          isBlocked: false,
          hasExistingRoom: false,
          isBilateralContact: false,
          hasAcceptedRequest: false,
          isActiveGuardian: false,
          isActiveGroupCoMember: false,
          hasPendingGroupInvite: false,
          isExitedGroupMember: true,
        ),
        isFalse,
      );
      expect(
        _evaluateDirectRoomGate(
          roomType: 'normal',
          targetMode: 'approved_only',
          isBlocked: false,
          hasExistingRoom: true,
          isBilateralContact: false,
          hasAcceptedRequest: false,
          isActiveGuardian: false,
          isActiveGroupCoMember: false,
          hasPendingGroupInvite: false,
          isExitedGroupMember: true,
        ),
        isTrue,
      );

      // Matriks DELETE chat_requests: (sender, receiver, third_party) x (pending, accepted)
      for (final actor in const ['sender', 'receiver', 'third_party']) {
        for (final status in const ['pending', 'accepted']) {
          final allowed = _evaluateChatRequestDeletePolicy(
            actor: actor,
            status: status,
          );
          expect(
            allowed,
            actor == 'sender' && status == 'pending',
            reason: 'DELETE ($actor, $status)',
          );
        }
      }
    });
  });
}
