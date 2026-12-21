import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/features/chat/screens/chat_list_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  group('Badge 1:1 bocor dari paket kontrol grup', () {
    final skdmPayload = jsonEncode({
      'type': 'group_skdm',
      'payload': {'group_id': 'grp-tim-mekaar', 'key_id': 1},
    });
    final skRequestPayload = jsonEncode({
      'type': 'group_sk_request',
      'payload': {
        'group_id': 'grp-tim-mekaar',
        'requester_id': 'user-mika',
        'target_sender_id': 'user-mekaar',
        'key_id': 1,
      },
    });

    test(
      'paket_kontrol_grup_tidak_menaikkan_badge_1on1',
      () {
        // Simulasi kondisi Probe B (ruang d3d97aee): 5 system+encrypted belum hidden,
        // 2 system+encrypted sudah hidden, 0 text unread.
        final rows = <Map<String, dynamic>>[
          for (var i = 0; i < 5; i++)
            {
              'id': 'skdm-unhidden-$i',
              'msg_type': 'system',
              'is_encrypted': true,
              'is_deleted': false,
              'is_silent_deleted': false,
              'content': 'ciphertext-skdm-$i',
            },
          for (var i = 0; i < 2; i++)
            {
              'id': 'skdm-hidden-$i',
              'msg_type': 'system',
              'is_encrypted': true,
              'is_deleted': false,
              'is_silent_deleted': false,
              'content': 'ciphertext-hidden-$i',
            },
          {
            'id': 'sk-req-raw',
            'msg_type': 'system',
            'is_encrypted': false,
            'is_deleted': false,
            'is_silent_deleted': false,
            'content': skRequestPayload,
          },
          {
            'id': 'skdm-raw',
            'msg_type': 'system',
            'is_encrypted': false,
            'is_deleted': false,
            'is_silent_deleted': false,
            'content': skdmPayload,
          },
        ];

        final hiddenIds = {'skdm-hidden-0', 'skdm-hidden-1'};
        final countable = rows
            .where(
              (r) => ChatRepository.isInboxCountableRow(
                r,
                hiddenMsgIds: hiddenIds,
              ),
            )
            .toList();

        expect(countable, isEmpty);
      },
    );

    test(
      'isInboxCountableRow meloloskan pesan pengguna sah dan pesan sistem non-kontrol',
      () {
        expect(
          ChatRepository.isInboxCountableRow({
            'id': 'msg-text-1',
            'msg_type': 'text',
            'is_encrypted': true,
            'is_deleted': false,
            'is_silent_deleted': false,
            'content': 'ciphertext-user',
          }),
          isTrue,
        );

        expect(
          ChatRepository.isInboxCountableRow({
            'id': 'msg-sys-visible',
            'msg_type': 'system',
            'is_encrypted': false,
            'is_deleted': false,
            'is_silent_deleted': false,
            'content': 'Mika bergabung ke grup',
          }),
          isTrue,
        );

        expect(
          ChatRepository.isInboxCountableRow({
            'id': 'msg-silent-del',
            'msg_type': 'text',
            'is_encrypted': true,
            'is_deleted': false,
            'is_silent_deleted': true,
            'content': 'ciphertext',
          }),
          isFalse,
        );

        expect(
          ChatRepository.isInboxCountableRow({
            'id': 'msg-hidden',
            'msg_type': 'text',
            'is_encrypted': true,
            'is_deleted': false,
            'is_silent_deleted': false,
            'content': 'ciphertext',
          }, hiddenMsgIds: {'msg-hidden'}),
          isFalse,
        );

        expect(
          ChatRepository.isInboxCountableRow({
            'id': 'msg-control-v2',
            'msg_type': 'text',
            'is_encrypted': true,
            'is_deleted': false,
            'is_silent_deleted': false,
            'is_control_event': true,
            'content': 'ciphertext',
          }),
          isFalse,
        );
      },
    );

    test(
      'unifyDirectRoomsForDisplay: ruang direct kosong/kontrol tidak mendominasi atau menambah badge',
      () {
        final realTs = DateTime.parse('2026-12-21T13:35:54Z');
        final rooms = <Map<String, dynamic>>[
          {
            'id': 'room-normal-control-only',
            'otherUserId': 'user-mika',
            'isGroup': false,
            'isGuardian': false,
            'lastMessage': 'Mulai percakapan...',
            'timestamp': null,
            // Mensimulasikan badge basi hasil cache lama sebelum refresh bersih
            'unreadCount': 7,
            'isArchived': false,
          },
          {
            'id': 'room-guardian-real',
            'otherUserId': 'user-mika',
            'isGroup': false,
            'isGuardian': true,
            'lastMessage': 'Halo kak',
            'timestamp': realTs,
            'unreadCount': 1,
            'isArchived': false,
          },
        ];

        final unified = unifyDirectRoomsForDisplay(rooms);
        expect(unified.length, equals(1));
        expect(unified.first['id'], equals('room-guardian-real'));
        expect(unified.first['lastMessage'], equals('Halo kak'));
        expect(unified.first['timestamp'], equals(realTs));
        expect(unified.first['unreadCount'], equals(1));
        expect(unified.first['isGuardian'], isTrue);
      },
    );

    test(
      'fetchInboxRpcWithAuthRetry: 42501/PGRST301 melakukan refreshSession dan retry RPC 1x sebelum fallback',
      () async {
        // Skenario 1: Gagal 42501 sekali -> refresh -> retry RPC berhasil (tidak jatuh ke legacy)
        var rpcCalls = 0;
        var refreshCalls = 0;
        final resultOk = await ChatRepository.fetchInboxRpcWithAuthRetry(
          callRpc: () async {
            rpcCalls++;
            if (rpcCalls == 1) {
              throw const PostgrestException(
                message: 'JWT expired',
                code: '42501',
              );
            }
            return [
              {'id': 'room-1', 'unreadCount': 0},
            ];
          },
          refreshSession: () async {
            refreshCalls++;
          },
        );
        expect(resultOk, isNotNull);
        expect(rpcCalls, equals(2));
        expect(refreshCalls, equals(1));

        // Skenario 2: Gagal PGRST301 2x -> refresh 1x -> fallback (return null)
        rpcCalls = 0;
        refreshCalls = 0;
        final resultFallback = await ChatRepository.fetchInboxRpcWithAuthRetry(
          callRpc: () async {
            rpcCalls++;
            throw const PostgrestException(
              message: 'JWT invalid',
              code: 'PGRST301',
            );
          },
          refreshSession: () async {
            refreshCalls++;
          },
        );
        expect(resultFallback, isNull);
        expect(rpcCalls, equals(2));
        expect(refreshCalls, equals(1));

        // Skenario 3: AuthException langsung rethrow tanpa retry / fallback
        rpcCalls = 0;
        refreshCalls = 0;
        await expectLater(
          ChatRepository.fetchInboxRpcWithAuthRetry(
            callRpc: () async {
              rpcCalls++;
              throw const AuthException('Not authenticated');
            },
            refreshSession: () async {
              refreshCalls++;
            },
          ),
          throwsA(isA<AuthException>()),
        );
        expect(rpcCalls, equals(1));
        expect(refreshCalls, equals(0));
      },
    );

    test(
      'pemeriksaan struktural: semua jalur inbox unread menyaring paket kontrol internal',
      () {
        final chatRepoSrc =
            File('lib/data/repositories/chat_repository.dart').readAsStringSync();
        final mig122Src = File(
          'supabase/migrations/122_guard_inbox_unauthenticated_empty_list.sql',
        ).readAsStringSync();

        // 1. Migrasi 122 menyaring paket kontrol di unread_counts dan last_messages (2 kemunculan)
        final migMatches = RegExp(
          r"NOT \(m\.msg_type = 'system' AND m\.is_encrypted = TRUE\)",
        ).allMatches(mig122Src);
        expect(migMatches.length, equals(2));

        // 2. chat_repository.dart memakai legacyInboxNonControlOrFilter di kedua query legacy
        //    (unreadQuery dan lastMsgQuery sebelum .limit(10))
        final orFilterMatches = RegExp(
          r'\.or\(legacyInboxNonControlOrFilter\)',
        ).allMatches(chatRepoSrc);
        expect(orFilterMatches.length, equals(2));

        // 3. Filter lastMsgQuery muncul SEBELUM .limit(10)
        final lastMsgIdx = chatRepoSrc.indexOf('var lastMsgQuery =');
        final lastMsgOrIdx = chatRepoSrc.indexOf(
          '.or(legacyInboxNonControlOrFilter)',
          lastMsgIdx,
        );
        final lastMsgLimitIdx = chatRepoSrc.indexOf('.limit(10)', lastMsgIdx);
        expect(lastMsgIdx, greaterThan(-1));
        expect(lastMsgOrIdx, greaterThan(lastMsgIdx));
        expect(lastMsgOrIdx, lessThan(lastMsgLimitIdx));

        // 4. resolveRpcUnreadCount tetap menyaring msg_type != system
        expect(chatRepoSrc.contains(".neq('msg_type', 'system')"), isTrue);
      },
    );
  });
}
