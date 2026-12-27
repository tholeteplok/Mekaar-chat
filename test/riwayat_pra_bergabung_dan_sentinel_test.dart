import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/utils/e2ee_sentinel_presenter.dart';
import 'package:mekaar_chat/core/utils/group_resend_marker_resolver.dart';
import 'package:mekaar_chat/core/utils/message_preview_resolver.dart';
import 'package:mekaar_chat/core/widgets/bubbles/group_resend_indicator.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_composer.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_message_list_view.dart';
import 'package:mekaar_chat/features/chat/widgets/document_send_preview_sheet.dart';
import 'package:mekaar_chat/features/chat/widgets/image_send_preview_sheet.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _RecordingQuerySupabaseClient extends Fake implements SupabaseClient {
  final Map<String, Object?> participantRowsByRoom;
  final Map<String, Map<String, dynamic>> messageRowsById;
  final List<String> events;
  final Future<void> Function()? beforeParticipantReturn;

  _RecordingQuerySupabaseClient({
    required this.participantRowsByRoom,
    required this.messageRowsById,
    required this.events,
    this.beforeParticipantReturn,
  });

  @override
  SupabaseQueryBuilder from(String table) =>
      _FakeQueryBuilder(this, table);
}

class _FakeQueryBuilder extends Fake implements SupabaseQueryBuilder {
  final _RecordingQuerySupabaseClient _client;
  final String _table;

  _FakeQueryBuilder(this._client, this._table);

  @override
  PostgrestFilterBuilder<List<Map<String, dynamic>>> select([
    String columns = '*',
  ]) => _FakeFilterBuilder(_client, _table, columns);
}

class _FakeFilterBuilder extends Fake
    implements PostgrestFilterBuilder<List<Map<String, dynamic>>> {
  final _RecordingQuerySupabaseClient _client;
  final String _table;
  final String _columns;
  final Map<String, Object> _eq = {};

  _FakeFilterBuilder(this._client, this._table, this._columns);

  @override
  PostgrestFilterBuilder<List<Map<String, dynamic>>> eq(
    String column,
    Object value,
  ) {
    _eq[column] = value;
    return this;
  }

  @override
  PostgrestTransformBuilder<Map<String, dynamic>?> maybeSingle() =>
      _FakeTransformBuilder(_client, _table, _columns, _eq);

  @override
  PostgrestTransformBuilder<List<Map<String, dynamic>>> order(
    String column, {
    bool ascending = false,
    bool nullsFirst = false,
    String? referencedTable,
  }) => _FakeListTransformBuilder(_client, _table, _eq);

  @override
  Future<R> then<R>(
    FutureOr<R> Function(List<Map<String, dynamic>> value) onValue, {
    Function? onError,
  }) async {
    _client.events.add('query:$_table');
    return Future<List<Map<String, dynamic>>>.value(const []).then(
      onValue,
      onError: onError,
    );
  }

  @override
  Future<List<Map<String, dynamic>>> timeout(
    Duration timeLimit, {
    FutureOr<List<Map<String, dynamic>>> Function()? onTimeout,
  }) async {
    _client.events.add('query:$_table');
    return const [];
  }
}

class _FakeListTransformBuilder extends Fake
    implements PostgrestTransformBuilder<List<Map<String, dynamic>>> {
  final _RecordingQuerySupabaseClient _client;
  final String _table;
  final Map<String, Object> _eq;

  _FakeListTransformBuilder(this._client, this._table, this._eq);

  @override
  PostgrestTransformBuilder<List<Map<String, dynamic>>> limit(
    int count, {
    String? referencedTable,
  }) => this;

  @override
  Future<List<Map<String, dynamic>>> timeout(
    Duration timeLimit, {
    FutureOr<List<Map<String, dynamic>>> Function()? onTimeout,
  }) async {
    _client.events.add('fetch:$_table:${_eq['room_id'] ?? ''}');
    return const [];
  }
}

class _FakeTransformBuilder extends Fake
    implements PostgrestTransformBuilder<Map<String, dynamic>?> {
  final _RecordingQuerySupabaseClient _client;
  final String _table;
  final String _columns;
  final Map<String, Object> _eq;

  _FakeTransformBuilder(this._client, this._table, this._columns, this._eq);

  @override
  Future<Map<String, dynamic>?> timeout(
    Duration timeLimit, {
    FutureOr<Map<String, dynamic>?> Function()? onTimeout,
  }) => _resolve();

  @override
  Future<R> then<R>(
    FutureOr<R> Function(Map<String, dynamic>? value) onValue, {
    Function? onError,
  }) => _resolve().then(onValue, onError: onError);

  Future<Map<String, dynamic>?> _resolve() async {
    if (_table == 'room_participants') {
      _client.events.add('meta_start:$_table:$_columns');
      if (_client.beforeParticipantReturn != null) {
        await _client.beforeParticipantReturn!();
      }
      final roomId = _eq['room_id']?.toString() ?? '';
      final val = _client.participantRowsByRoom[roomId];
      _client.events.add('meta_end:$_table');
      if (val is Map<String, dynamic>) return val;
      if (val is String) return {'history_cleared_at': val};
      return null;
    }
    if (_table == 'messages') {
      final msgId = _eq['id']?.toString() ?? '';
      _client.events.add('fetch_message:$msgId');
      return _client.messageRowsById[msgId];
    }
    return null;
  }
}

class _FakeSupabaseService implements SupabaseService {
  final SupabaseClient _client;
  final String _userId;

  _FakeSupabaseService(this._client, {String userId = 'user-new'})
    : _userId = userId;

  @override
  String? get currentUserId => _userId;

  @override
  SupabaseClient get client => _client;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const sqlChannel = MethodChannel('com.davidmartos96.sqflite_sqlcipher');

  group('Struktural migrasi 183 & probe SQL', () {
    test('definisi add_group_members terbaru mengisi history_cleared_at di INSERT dan UPDATE re-join serta mempertahankan guard migrasi 180', () {
      final mig183 = File(
        'supabase/migrations/183_add_group_members_set_initial_history_cleared_at.sql',
      );
      expect(mig183.existsSync(), isTrue);
      final sql = mig183.readAsStringSync();

      expect(sql, contains('BEGIN;'));
      expect(sql, contains('COMMIT;'));
      expect(
        sql,
        contains('CREATE OR REPLACE FUNCTION public.add_group_members('),
      );

      final insertStart = sql.indexOf('IF NOT FOUND THEN');
      final rejoinStart = sql.indexOf('ELSIF v_existing_deleted_at IS NOT NULL THEN');
      expect(insertStart, greaterThan(-1));
      expect(rejoinStart, greaterThan(insertStart));

      final insertBranch = sql.substring(insertStart, rejoinStart);
      final insertMatch = RegExp(
        r'INSERT INTO public\.room_participants\s*\(([^)]+)\)\s*VALUES\s*\(([\s\S]*?)\)\s*ON CONFLICT',
      ).firstMatch(insertBranch);
      expect(insertMatch, isNotNull);

      List<String> splitTopLevel(String raw) {
        final parts = <String>[];
        final buf = StringBuffer();
        var depth = 0;
        for (var i = 0; i < raw.length; i++) {
          final ch = raw[i];
          if (ch == '(') depth++;
          if (ch == ')') depth--;
          if (ch == ',' && depth == 0) {
            final item = buf.toString().trim();
            if (item.isNotEmpty) parts.add(item);
            buf.clear();
          } else {
            buf.write(ch);
          }
        }
        final tail = buf.toString().trim();
        if (tail.isNotEmpty) parts.add(tail);
        return parts;
      }

      final cols = splitTopLevel(insertMatch!.group(1)!);
      final vals = splitTopLevel(insertMatch.group(2)!);
      expect(cols.length, equals(vals.length));
      final colValueMap = <String, String>{
        for (var i = 0; i < cols.length; i++) cols[i]: vals[i],
      };
      expect(colValueMap['joined_at'], equals('NOW()'));
      expect(colValueMap['history_cleared_at'], equals('NOW()'));
      expect(colValueMap['deleted_at'], equals('NULL'));
      expect(colValueMap['role'], equals("'member'"));

      final rejoinBranch = sql.substring(rejoinStart);
      expect(rejoinBranch, contains("mekaar.in_add_group_members_rpc"));
      expect(rejoinBranch, contains('EXCEPTION WHEN OTHERS THEN'));
      expect(rejoinBranch, contains('joined_at = NOW()'));
      expect(rejoinBranch, contains('history_cleared_at = NOW()'));

      expect(
        sql,
        contains(
          'REVOKE ALL ON FUNCTION public.add_group_members(UUID, UUID[]) FROM PUBLIC, anon;',
        ),
      );
      expect(
        sql,
        contains(
          'GRANT EXECUTE ON FUNCTION public.add_group_members(UUID, UUID[]) TO authenticated;',
        ),
      );
      expect(sql, isNot(contains('UPDATE public.room_participants\nSET history_cleared_at')));
    });

    test('probe_add_group_members_183.sql dibungkus BEGIN..ROLLBACK dan memuat seluruh skenario', () {
      final probe = File('supabase/probes/probe_add_group_members_183.sql');
      expect(probe.existsSync(), isTrue);
      final sql = probe.readAsStringSync();

      expect(sql, contains('BEGIN;'));
      expect(sql, contains('ROLLBACK;'));
      expect(sql, contains('Prasyarat: Migrasi 179, 180, dan 183'));
      expect(sql, contains('01_rpc_present_and_secured'));
      expect(sql, contains('02_new_member_history_cleared_at_set'));
      expect(sql, contains('03_former_member_rejoin_clears_history'));
      expect(sql, contains('04_active_member_readd_preserves_history_cleared_at'));
      expect(sql, contains('05_active_founder_null_history_preserved'));
      expect(sql, contains('06_blocked_and_auth_guards_intact'));
      expect(sql, contains('v_blocked_exists'));
      expect(sql, contains('NOT v_blocked_exists'));
      expect(sql, contains('PASS'));
      expect(sql, contains('FAIL'));
    });
  });

  group('anggota_baru_tanpa_riwayat_pra_bergabung', () {
    late List<Map<String, Object?>> fakeRows;
    late List<String> deletedLocalIds;

    setUp(() async {
      fakeRows = <Map<String, Object?>>[];
      deletedLocalIds = <String>[];
      FlutterSecureStorage.setMockInitialValues(<String, String>{});

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(sqlChannel, (MethodCall call) async {
        switch (call.method) {
          case 'getDatabasesPath':
            return '.';
          case 'openDatabase':
            return 1;
          case 'query':
          case 'rawQuery':
            final map = call.arguments as Map<dynamic, dynamic>? ?? const {};
            final sql = map['sql']?.toString() ?? '';
            final args = map['arguments'] as List<dynamic>? ?? const [];
            if (sql.contains('FROM local_messages')) {
              if (RegExp(r'\bid\s*=\s*\?').hasMatch(sql) && args.isNotEmpty) {
                final id = args.first?.toString();
                final matched = fakeRows.where((r) => r['id'] == id).toList();
                if (matched.isEmpty) {
                  return <String, dynamic>{'columns': <String>[], 'rows': <List<Object?>>[]};
                }
                final cols = matched.first.keys.toList();
                return <String, dynamic>{
                  'columns': cols,
                  'rows': matched.map((r) => cols.map((c) => r[c]).toList()).toList(),
                };
              }
              final roomId = args.isNotEmpty ? args.first?.toString() : null;
              final matched = fakeRows
                  .where((r) => r['room_id'] == roomId)
                  .toList()
                ..sort(
                  (a, b) => DateTime.parse(a['created_at'] as String).compareTo(
                    DateTime.parse(b['created_at'] as String),
                  ),
                );
              if (matched.isEmpty) {
                return <String, dynamic>{'columns': <String>[], 'rows': <List<Object?>>[]};
              }
              final cols = matched.first.keys.toList();
              return <String, dynamic>{
                'columns': cols,
                'rows': matched.map((r) => cols.map((c) => r[c]).toList()).toList(),
              };
            }
            return <String, dynamic>{'columns': <String>[], 'rows': <List<Object?>>[]};
          case 'delete':
          case 'update':
            final map = call.arguments as Map<dynamic, dynamic>? ?? const {};
            final sql = (map['sql']?.toString() ?? '').toUpperCase();
            if (call.method == 'delete' || sql.startsWith('DELETE')) {
              final args = map['arguments'] as List<dynamic>? ?? const [];
              if (args.isNotEmpty) {
                deletedLocalIds.add(args.first.toString());
              }
              return 1;
            }
            return 0;
          case 'execute':
          case 'insert':
          case 'closeDatabase':
            return 0;
          default:
            return null;
        }
      });

      await LocalMessageDatabase.instance.switchMode(isDecoy: false);
    });

    tearDown(() async {
      await LocalMessageDatabase.instance.switchMode(isDecoy: true);
      await LocalMessageDatabase.instance.switchMode(isDecoy: false);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(sqlChannel, null);
    });

    Map<String, Object?> row({
      required String id,
      required String roomId,
      required String senderId,
      required String content,
      required String createdAtIso,
    }) => {
      'id': id,
      'room_id': roomId,
      'sender_id': senderId,
      'content': content,
      'media_url': null,
      'msg_type': 'text',
      'is_view_once': 0,
      'is_opened': 0,
      'opened_at': null,
      'reply_to_id': null,
      'is_deleted': 0,
      'is_silent_deleted': 0,
      'auto_delete_at': null,
      'edited_at': null,
      'reactions': '{}',
      'created_at': createdAtIso,
      'updated_at': createdAtIso,
      'is_encrypted': 0,
      'is_forwarded': 0,
    };

    test('parseHistoryClearedAt tidak memangkas clock-skew ke masa kini', () {
      final futureIso = DateTime.now()
          .toUtc()
          .add(const Duration(minutes: 5))
          .toIso8601String();
      final parsed = ChatRepository.parseHistoryClearedAt(futureIso);
      expect(parsed, equals(DateTime.parse(futureIso).toUtc()));

      // Pesan 1 menit sebelum batas server tetap terblokir meski jam lokal tertinggal
      final preJoin = parsed!.subtract(const Duration(minutes: 1));
      final postJoin = parsed.add(const Duration(seconds: 1));
      expect(
        ChatRepository.isAllowedByHistoryClearedAt(preJoin, parsed),
        isFalse,
      );
      expect(
        ChatRepository.isAllowedByHistoryClearedAt(parsed, parsed),
        isFalse,
      );
      expect(
        ChatRepository.isAllowedByHistoryClearedAt(postJoin, parsed),
        isTrue,
      );
    });

    test('matriks riwayat: anggota baru, bergabung kembali, aktif idempoten, pendiri grup', () {
      final tJoin = DateTime.parse('2026-12-23T09:00:00Z');
      final tPre = DateTime.parse('2026-12-23T08:58:00Z');
      final tPost = DateTime.parse('2026-12-23T09:10:00Z');

      // Anggota baru (history_cleared_at = tJoin)
      expect(ChatRepository.isAllowedByHistoryClearedAt(tPre, tJoin), isFalse);
      expect(ChatRepository.isAllowedByHistoryClearedAt(tJoin, tJoin), isFalse);
      expect(ChatRepository.isAllowedByHistoryClearedAt(tPost, tJoin), isTrue);

      // Bergabung kembali (history_cleared_at maju ke tRejoin)
      final tRejoin = DateTime.parse('2026-12-23T10:00:00Z');
      expect(ChatRepository.isAllowedByHistoryClearedAt(tPost, tRejoin), isFalse);
      expect(
        ChatRepository.isAllowedByHistoryClearedAt(
          DateTime.parse('2026-12-23T10:00:01Z'),
          tRejoin,
        ),
        isTrue,
      );

      // Anggota aktif ditambah ulang (history_cleared_at tetap di tJoin awal, tidak terpotong)
      expect(ChatRepository.isAllowedByHistoryClearedAt(tPost, tJoin), isTrue);

      // Pendiri grup (history_cleared_at = null -> seluruh riwayat terlihat)
      expect(ChatRepository.isAllowedByHistoryClearedAt(tPre, null), isTrue);
      expect(ChatRepository.isAllowedByHistoryClearedAt(tPost, null), isTrue);
    });

    test('initStream menahan cache lokal hingga metadata history_cleared_at selesai dan ensureMessageLoaded memblokir pesan pra-bergabung', () async {
      const roomId = 'grp-history-1';
      final tJoinIso = '2026-12-23T09:00:00Z';
      fakeRows = [
        row(
          id: 'm-pre',
          roomId: roomId,
          senderId: 'alice',
          content: GroupE2eeService.unrecoverableCounterSentinel,
          createdAtIso: '2026-12-23T08:58:00Z',
        ),
        row(
          id: 'm-post',
          roomId: roomId,
          senderId: 'alice',
          content: 'Halo sesudah gabung',
          createdAtIso: '2026-12-23T09:10:00Z',
        ),
      ];

      final events = <String>[];
      final client = _RecordingQuerySupabaseClient(
        participantRowsByRoom: {roomId: tJoinIso},
        messageRowsById: {
          'm-pre-remote': {
            'id': 'm-pre-remote',
            'room_id': roomId,
            'sender_id': 'alice',
            'content': 'Rahasia pra-bergabung',
            'msg_type': 'text',
            'created_at': '2026-12-23T08:55:00Z',
            'updated_at': '2026-12-23T08:55:00Z',
            'is_encrypted': false,
            'is_deleted': false,
          },
          'm-post-remote': {
            'id': 'm-post-remote',
            'room_id': roomId,
            'sender_id': 'alice',
            'content': 'Pesan sesudah gabung dari remote',
            'msg_type': 'text',
            'created_at': '2026-12-23T09:12:00Z',
            'updated_at': '2026-12-23T09:12:00Z',
            'is_encrypted': false,
            'is_deleted': false,
          },
        },
        events: events,
        beforeParticipantReturn: () async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        },
      );

      final repo = ChatRepository(_FakeSupabaseService(client));
      final emitted = <List<Message>>[];
      final sub = repo.streamMessages(roomId).listen(emitted.add);
      addTearDown(() async {
        await sub.cancel();
        repo.clearSessionCaches();
      });

      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (emitted.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      await Future<void>.delayed(const Duration(milliseconds: 30));

      // Tidak ada emisi yang memuat m-pre bahkan pada emisi pertama
      expect(emitted, isNotEmpty);
      for (final batch in emitted) {
        expect(batch.map((m) => m.id), isNot(contains('m-pre')));
      }
      expect(emitted.first.map((m) => m.id), equals(['m-post']));
      expect(deletedLocalIds, contains('m-pre'));

      // Metadata selalu selesai sebelum fetch messages
      final metaEndIdx = events.indexOf('meta_end:room_participants');
      final fetchIdx = events.indexOf('fetch:messages:$roomId');
      expect(metaEndIdx, greaterThan(-1));
      if (fetchIdx != -1) {
        expect(metaEndIdx, lessThan(fetchIdx));
      }

      // ensureMessageLoaded menolak pesan pra-bergabung baik lokal maupun remote
      expect(await repo.ensureMessageLoaded(roomId, 'm-pre'), isNull);
      expect(await repo.ensureMessageLoaded(roomId, 'm-pre-remote'), isNull);

      // Pesan sesudah bergabung tetap dapat dimuat
      final loadedPost = await repo.ensureMessageLoaded(roomId, 'm-post-remote');
      expect(loadedPost, isNotNull);
      expect(loadedPost!.content, equals('Pesan sesudah gabung dari remote'));

      // ingestIncomingMessage mengabaikan pesan pra-bergabung
      repo.ingestIncomingMessage(
        Message(
          id: 'm-pre-inject',
          roomId: roomId,
          senderId: 'alice',
          content: 'Inject lama',
          type: MessageType.text,
          createdAt: DateTime.parse('2026-12-23T08:59:59Z'),
          updatedAt: DateTime.parse('2026-12-23T08:59:59Z'),
        ),
      );
      expect(repo.activeRoomMessagePools[roomId]?.containsKey('m-pre-inject'), isFalse);
    });

    test('interleaving_sync_dan_ingest_saat_metadata_ditahan', () async {
      final tJoin = DateTime.parse('2026-12-23T09:00:00Z');
      final tPre = DateTime.parse('2026-12-23T08:50:00Z');
      final tPost = DateTime.parse('2026-12-23T09:05:00Z');
      const roomId = 'grp-interleave-meta';
      const failRoomId = 'grp-meta-fail-closed';

      fakeRows.add({
        'id': 'local-pre',
        'room_id': roomId,
        'sender_id': 'alice',
        'content': 'Lama lokal',
        'msg_type': 'text',
        'is_encrypted': 0,
        'is_deleted': 0,
        'is_silent_deleted': 0,
        'is_view_once': 0,
        'is_opened': 0,
        'is_forwarded': 0,
        'is_control_event': 0,
        'created_at': tPre.toIso8601String(),
        'updated_at': tPre.toIso8601String(),
      });

      final metaGate = Completer<void>();
      final events = <String>[];
      final client = _RecordingQuerySupabaseClient(
        participantRowsByRoom: {
          roomId: {'history_cleared_at': tJoin.toIso8601String()},
        },
        messageRowsById: const {},
        events: events,
        beforeParticipantReturn: () => metaGate.future,
      );

      final repo = ChatRepository(_FakeSupabaseService(client));
      final emitted = <List<Message>>[];
      final sub = repo.streamMessages(roomId).listen(emitted.add);
      addTearDown(() async {
        await sub.cancel();
        repo.clearSessionCaches();
      });

      // Beri kesempatan initStream berhenti tepat di await loadMetadataAndApplyFilters()
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Panggil sync & ingest saat metadata masih ditahan
      final syncFuture = repo.syncRoomMessagesNow(roomId);
      repo.ingestIncomingMessage(
        Message(
          id: 'ingest-pre',
          roomId: roomId,
          senderId: 'alice',
          content: 'Inject pra-bergabung',
          type: MessageType.text,
          createdAt: tPre,
          updatedAt: tPre,
        ),
      );
      repo.ingestIncomingMessage(
        Message(
          id: 'ingest-post',
          roomId: roomId,
          senderId: 'alice',
          content: 'Inject pasca-bergabung',
          type: MessageType.text,
          createdAt: tPost,
          updatedAt: tPost,
        ),
      );
      await syncFuture;
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Selama metadata ditahan: TIDAK boleh ada emisi atau fetch messages
      expect(emitted, isEmpty);
      expect(events.where((e) => e.startsWith('fetch:messages:')), isEmpty);

      // Lepaskan metadata -> hanya ingest-post yang lolos; local-pre & ingest-pre tersaring
      metaGate.complete();
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (emitted.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(emitted, isNotEmpty);
      for (final batch in emitted) {
        final ids = batch.map((m) => m.id).toList();
        expect(ids, isNot(contains('local-pre')));
        expect(ids, isNot(contains('ingest-pre')));
      }
      expect(
        emitted.last.map((m) => m.id).toList(),
        contains('ingest-post'),
      );

      // Fail-closed saat metadata query gagal tanpa cache _lastKnownHistoryClearedAt
      fakeRows.add({
        'id': 'fail-local-pre',
        'room_id': failRoomId,
        'sender_id': 'alice',
        'content': 'Harus ditahan fail-closed',
        'msg_type': 'text',
        'is_encrypted': 0,
        'is_deleted': 0,
        'is_silent_deleted': 0,
        'is_view_once': 0,
        'is_opened': 0,
        'is_forwarded': 0,
        'is_control_event': 0,
        'created_at': tPre.toIso8601String(),
        'updated_at': tPre.toIso8601String(),
      });
      final failEvents = <String>[];
      final failClient = _RecordingQuerySupabaseClient(
        participantRowsByRoom: const {},
        messageRowsById: const {},
        events: failEvents,
        beforeParticipantReturn: () async {
          throw Exception('network down');
        },
      );
      final failRepo = ChatRepository(_FakeSupabaseService(failClient));
      final failEmitted = <List<Message>>[];
      final failSub = failRepo.streamMessages(failRoomId).listen(failEmitted.add);
      addTearDown(() async {
        await failSub.cancel();
        failRepo.clearSessionCaches();
      });
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(failEmitted, isEmpty);
      expect(failEvents.where((e) => e.startsWith('fetch:messages:')), isEmpty);
    });
  });

  group('Hardening 6 butir: edit/copy sentinel, inbox createdAt & label resend, jump isGroup, batas 5A', () {
    test('getEditRestrictionReason menolak sentinel & ChatAppBar mengecualikan sentinel pada canEdit/hasCopyableText', () {
      final client = _RecordingQuerySupabaseClient(
        participantRowsByRoom: const {},
        messageRowsById: const {},
        events: <String>[],
      );
      final repo = ChatRepository(_FakeSupabaseService(client));
      final now = DateTime.parse('2026-12-23T10:00:00Z');
      final sentinelMsg = Message(
        id: 'sent-edit-1',
        roomId: 'r1',
        senderId: 'me',
        content: GroupE2eeService.pendingKeySentinel,
        type: MessageType.text,
        createdAt: now.subtract(const Duration(minutes: 1)),
        updatedAt: now.subtract(const Duration(minutes: 1)),
      );
      expect(
        repo.getEditRestrictionReason(
          sentinelMsg,
          isGuardianRoom: false,
          now: now,
        ),
        isNotNull,
      );

      final appBarSrc = File(
        'lib/features/chat/widgets/chat_app_bar.dart',
      ).readAsStringSync();
      expect(
        appBarSrc,
        contains('!E2eeSentinelPresenter.isSentinel(singleSelectedMsg.content)'),
      );
      expect(
        appBarSrc,
        contains('!E2eeSentinelPresenter.isSentinel(m.content)'),
      );
    });

    test('MessagePreviewResolver meneruskan createdAt ke sentinel & memberi label Permintaan kirim ulang', () {
      final oldCreatedAt = DateTime.now().toUtc().subtract(
        const Duration(minutes: 20),
      );
      expect(
        MessagePreviewResolver.formatChatListPreview(
          type: MessageType.text,
          content: GroupE2eeService.pendingKeySentinel,
          createdAt: oldCreatedAt,
        ),
        equals(E2eeSentinelPresenter.staleOrUnrecoverableText),
      );
      expect(
        MessagePreviewResolver.formatChatListPreview(
          type: MessageType.text,
          content: GroupE2eeService.groupResendRequestText,
        ),
        equals('Permintaan kirim ulang'),
      );
      expect(
        MessagePreviewResolver.sanitizeLastMessage(
          GroupE2eeService.groupResendRequestText,
        ),
        equals('Permintaan kirim ulang'),
      );
    });

    test('_jumpToMessage meneruskan isGroup & batas jujur 5A terdokumentasi di resolver', () {
      final chatScreenSrc = File(
        'lib/features/chat/screens/chat_screen.dart',
      ).readAsStringSync();
      final jumpIdx = chatScreenSrc.indexOf('Future<void> _jumpToMessage(');
      expect(jumpIdx, greaterThan(-1));
      final jumpEnd = chatScreenSrc.indexOf('final targetIndex =', jumpIdx);
      final jumpSlice = chatScreenSrc.substring(jumpIdx, jumpEnd);
      expect(jumpSlice, contains('isGroup: _effectiveIsGroup'));

      final resolverSrc = File(
        'lib/core/utils/group_resend_marker_resolver.dart',
      ).readAsStringSync();
      expect(resolverSrc, contains('Keputusan 5A'));
    });
  });

  group('Sentinel tidak bocor di seluruh permukaan', () {
    test('struktural grep: literal sentinel hanya ada di definisi konstanta service', () {
      const literals = [
        '[mekaar_group_pending_key]',
        '[mekaar_group_unrecoverable_counter]',
        '[mekaar_group_undecryptable]',
        '[mekaar_undecryptable_payload]',
      ];
      const allowedFiles = {
        'lib/data/services/group_e2ee_service.dart',
        'lib/data/services/e2ee_service.dart',
      };

      final violations = <String>[];
      final libDir = Directory('lib');
      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final normalized = entity.path.replaceAll('\\', '/');
        final content = entity.readAsStringSync();
        for (final lit in literals) {
          if (content.contains(lit)) {
            if (!allowedFiles.contains(normalized)) {
              violations.add('$normalized memuat literal $lit');
            } else {
              // Pastikan masing-masing literal hanya muncul satu kali (baris konstanta)
              final count = lit.allMatches(content).length;
              if (count > 1) {
                violations.add('$normalized memuat $lit sebanyak $count kali (duplikat)');
              }
            }
          }
        }
      }
      expect(violations, isEmpty, reason: violations.join('\n'));
    });

    test('E2eeSentinelPresenter, MessagePreviewResolver, dan Message.searchableText menyaring seluruh sentinel', () {
      final tNow = DateTime.parse('2026-12-23T10:00:00Z');
      final tFresh = DateTime.parse('2026-12-23T09:58:00Z');
      final tStale = DateTime.parse('2026-12-23T09:40:00Z');

      expect(
        E2eeSentinelPresenter.humanTextFor(
          GroupE2eeService.pendingKeySentinel,
          createdAt: tFresh,
          now: tNow,
        ),
        equals(E2eeSentinelPresenter.pendingKeyFreshText),
      );
      expect(
        E2eeSentinelPresenter.humanTextFor(
          GroupE2eeService.pendingKeySentinel,
          createdAt: tStale,
          now: tNow,
        ),
        equals(E2eeSentinelPresenter.staleOrUnrecoverableText),
      );
      expect(
        E2eeSentinelPresenter.humanTextFor(
          GroupE2eeService.unrecoverableCounterSentinel,
          createdAt: tNow,
          now: tNow,
        ),
        equals(E2eeSentinelPresenter.staleOrUnrecoverableText),
      );
      expect(
        E2eeSentinelPresenter.humanTextFor(GroupE2eeService.undecryptableSentinel),
        equals(E2eeSentinelPresenter.undecryptableText),
      );
      expect(
        E2eeSentinelPresenter.humanTextFor(E2eeService.undecryptableSentinel),
        equals(E2eeSentinelPresenter.undecryptableText),
      );

      for (final sentinel in [
        GroupE2eeService.pendingKeySentinel,
        GroupE2eeService.unrecoverableCounterSentinel,
        GroupE2eeService.undecryptableSentinel,
        E2eeService.undecryptableSentinel,
      ]) {
        final preview = MessagePreviewResolver.formatChatListPreview(
          type: MessageType.text,
          content: sentinel,
        );
        expect(preview, isNot(contains('[mekaar_')));
        final sanitized = MessagePreviewResolver.sanitizeLastMessage(sentinel);
        expect(sanitized, isNot(contains('[mekaar_')));

        final msg = Message(
          id: 's-$sentinel',
          roomId: 'r1',
          senderId: 'alice',
          content: sentinel,
          type: MessageType.text,
          isEncrypted: true,
          createdAt: tStale,
          updatedAt: tStale,
        );
        expect(msg.searchableText, isNull);
      }

      final resendReq = Message(
        id: 'req-search',
        roomId: 'r1',
        senderId: 'bob',
        content: GroupE2eeService.groupResendRequestText,
        type: MessageType.text,
        replyToId: 'orig-1',
        createdAt: tNow,
        updatedAt: tNow,
      );
      expect(resendReq.searchableText, isNull);
    });

    test('canForwardMessage, canEditMessage, dan filter salin massal mengecualikan sentinel saja', () {
      final repo = ChatRepository(
        _FakeSupabaseService(
          _RecordingQuerySupabaseClient(
            participantRowsByRoom: const {},
            messageRowsById: const {},
            events: const [],
          ),
        ),
      );
      final ts = DateTime.parse('2026-12-23T09:50:00Z');
      final sentinelMsg = Message(
        id: 'm-sent',
        roomId: 'r1',
        senderId: 'alice',
        content: GroupE2eeService.pendingKeySentinel,
        type: MessageType.text,
        isEncrypted: true,
        createdAt: ts,
        updatedAt: ts,
      );
      final normalMsg = Message(
        id: 'm-norm',
        roomId: 'r1',
        senderId: 'alice',
        content: 'Halo dunia',
        type: MessageType.text,
        createdAt: ts,
        updatedAt: ts,
      );

      expect(repo.canForwardMessage(sentinelMsg), isFalse);
      expect(repo.canForwardMessage(normalMsg), isTrue);
      expect(
        repo.canEditMessage(sentinelMsg, isGuardianRoom: false, now: ts),
        isFalse,
      );
      expect(
        repo.canEditMessage(normalMsg, isGuardianRoom: false, now: ts),
        isTrue,
      );

      final chatScreenSrc =
          File('lib/features/chat/screens/chat_screen.dart').readAsStringSync();
      expect(
        chatScreenSrc,
        contains('!E2eeSentinelPresenter.isSentinel(m.content)'),
      );
      final imgSheetSrc =
          File('lib/features/chat/widgets/image_send_preview_sheet.dart')
              .readAsStringSync();
      expect(imgSheetSrc, contains('E2eeSentinelPresenter.sanitizeContent('));
      final docSheetSrc =
          File('lib/features/chat/widgets/document_send_preview_sheet.dart')
              .readAsStringSync();
      expect(docSheetSrc, contains('E2eeSentinelPresenter.sanitizeContent('));
      expect(ImageSendPreviewSheet, isNotNull);
      expect(DocumentSendPreviewSheet, isNotNull);
    });

    testWidgets('ChatBubble kutipan balasan ke sentinel pending & unrecoverable menampilkan teks manusia', (tester) async {
      final stale = DateTime.now().toUtc().subtract(const Duration(minutes: 15));
      final fresh = DateTime.now().toUtc().subtract(const Duration(minutes: 1));

      final pendingFreshTarget = Message(
        id: 'pf',
        roomId: 'g1',
        senderId: 'alice',
        content: GroupE2eeService.pendingKeySentinel,
        type: MessageType.text,
        isEncrypted: true,
        createdAt: fresh,
        updatedAt: fresh,
      );
      final pendingStaleTarget = Message(
        id: 'ps',
        roomId: 'g1',
        senderId: 'alice',
        content: GroupE2eeService.pendingKeySentinel,
        type: MessageType.text,
        isEncrypted: true,
        createdAt: stale,
        updatedAt: stale,
      );
      final unrecovTarget = Message(
        id: 'uc',
        roomId: 'g1',
        senderId: 'alice',
        content: GroupE2eeService.unrecoverableCounterSentinel,
        type: MessageType.text,
        isEncrypted: true,
        createdAt: stale,
        updatedAt: stale,
      );
      final undecryptTarget = Message(
        id: 'ud',
        roomId: 'g1',
        senderId: 'alice',
        content: GroupE2eeService.undecryptableSentinel,
        type: MessageType.text,
        isEncrypted: true,
        createdAt: stale,
        updatedAt: stale,
      );

      Message replyTo(String id, Message target) => Message(
        id: id,
        roomId: 'g1',
        senderId: 'salma',
        content: 'Balasan untuk $id',
        type: MessageType.text,
        replyToId: target.id,
        createdAt: DateTime.now().toUtc(),
        updatedAt: DateTime.now().toUtc(),
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    ChatBubble(
                      message: replyTo('r1', pendingFreshTarget),
                      isMe: false,
                      replyToMessage: pendingFreshTarget,
                      replyToSenderName: 'Alice',
                    ),
                    ChatBubble(
                      message: replyTo('r2', pendingStaleTarget),
                      isMe: false,
                      replyToMessage: pendingStaleTarget,
                      replyToSenderName: 'Alice',
                    ),
                    ChatBubble(
                      message: replyTo('r3', unrecovTarget),
                      isMe: true,
                      replyToMessage: unrecovTarget,
                      replyToSenderName: 'Alice',
                    ),
                    ChatBubble(
                      message: replyTo('r4', undecryptTarget),
                      isMe: false,
                      replyToMessage: undecryptTarget,
                      replyToSenderName: 'Alice',
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      expect(find.textContaining('[mekaar_'), findsNothing);
      expect(
        find.text(E2eeSentinelPresenter.pendingKeyFreshText),
        findsOneWidget,
      );
      expect(
        find.text(E2eeSentinelPresenter.staleOrUnrecoverableText),
        findsNWidgets(2),
      );
      expect(find.text(E2eeSentinelPresenter.undecryptableText), findsOneWidget);
    });

    testWidgets('ChatComposer reply preview dan MessageContextMenu mematuhi pemetaan & blokir salin sentinel', (tester) async {
      final stale = DateTime.now().toUtc().subtract(const Duration(minutes: 10));
      final sentinelMsg = Message(
        id: 'm-cm',
        roomId: 'g1',
        senderId: 'alice',
        content: GroupE2eeService.unrecoverableCounterSentinel,
        type: MessageType.text,
        isEncrypted: true,
        createdAt: stale,
        updatedAt: stale,
      );

      final composerController = TextEditingController();
      final composerFocusNode = FocusNode();
      addTearDown(composerController.dispose);
      addTearDown(composerFocusNode.dispose);

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  Expanded(
                    child: MessageContextMenu(
                      message: sentinelMsg,
                      isMe: false,
                      canDelete: true,
                      canEdit: false,
                      canForward: false,
                    ),
                  ),
                  ChatComposer(
                    controller: composerController,
                    focusNode: composerFocusNode,
                    replyMessage: sentinelMsg,
                    replySenderName: 'Alice',
                    onSend: () {},
                    onCancelReply: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      expect(find.text('Salin Teks'), findsNothing);
      expect(find.textContaining('[mekaar_'), findsNothing);
      expect(
        find.text(E2eeSentinelPresenter.staleOrUnrecoverableText),
        findsOneWidget,
      );
    });
  });

  group('Penanda kirim ulang Opsi A', () {
    final t0 = DateTime.parse('2026-12-23T08:58:00Z');
    final t1 = DateTime.parse('2026-12-23T09:00:00Z');
    final t2 = DateTime.parse('2026-12-23T09:01:00Z');
    final t3 = DateTime.parse('2026-12-23T09:05:00Z');
    final t4 = DateTime.parse('2026-12-23T09:08:00Z');

    Message msg({
      required String id,
      required String senderId,
      required String content,
      String? replyToId,
      required DateTime createdAt,
      bool isSending = false,
    }) => Message(
      id: id,
      roomId: 'grp-1',
      senderId: senderId,
      content: content,
      type: MessageType.text,
      replyToId: replyToId,
      isEncrypted: true,
      createdAt: createdAt,
      updatedAt: createdAt,
      isSending: isSending,
    );

    test('buildItemEntries menyembunyikan bubble permintaan di grup tanpa pemisah tanggal yatim atau selisih unread', () {
      final original = msg(
        id: 'orig-1',
        senderId: 'alice',
        content: 'Pesan penting',
        createdAt: t0,
      );
      final reqDifferentDay = msg(
        id: 'req-next-day',
        senderId: 'bob',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: original.id,
        createdAt: DateTime.parse('2026-12-24T01:00:00Z'),
      );
      final normalIncoming = msg(
        id: 'msg-2',
        senderId: 'carol',
        content: 'Halo',
        createdAt: t1,
      );

      final entries = ChatMessageListView.buildItemEntries(
        [original, reqDifferentDay, normalIncoming],
        const [],
        entryLastReadAt: t0,
        currentUserId: 'alice',
        isGroup: true,
      );

      final renderedMsgIds = entries
          .where((e) => e.kind == ChatItemKind.message)
          .map((e) => e.message!.id)
          .toList();
      expect(renderedMsgIds, isNot(contains('req-next-day')));
      expect(renderedMsgIds, unorderedEquals(['orig-1', 'msg-2']));

      // Hanya 1 pemisah tanggal karena permintaan di hari berikutnya disaring keluar
      expect(
        entries.where((e) => e.kind == ChatItemKind.dateSeparator).length,
        equals(1),
      );
      // Unread count hanya menghitung normalIncoming (1), bukan permintaan kirim ulang
      final unread = entries.firstWhere(
        (e) => e.kind == ChatItemKind.unreadDivider,
      );
      expect(unread.unreadCount, equals(1));
    });

    test('aturan pemadaman penanda: balasan biasa tidak memadamkan, kirim ulang identik memadamkan, sisi peminta tetap padam', () {
      final origReadable = msg(
        id: 'o1',
        senderId: 'alice',
        content: 'Kunci pintu jam 9',
        createdAt: t0,
      );
      final origSentinel = msg(
        id: 'o1',
        senderId: 'alice',
        content: GroupE2eeService.unrecoverableCounterSentinel,
        createdAt: t0,
      );
      final reqBob = msg(
        id: 'req-bob',
        senderId: 'bob',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'o1',
        createdAt: t1,
      );
      final otherReply = msg(
        id: 'other-reply',
        senderId: 'carol',
        content: 'Kunci pintu jam 9',
        replyToId: 'o1',
        createdAt: t2,
      );
      final senderNormalReply = msg(
        id: 'sender-normal',
        senderId: 'alice',
        content: 'Oh sebentar saya cek dulu',
        replyToId: 'o1',
        createdAt: t2,
      );
      final senderActualResend = msg(
        id: 'sender-resend',
        senderId: 'alice',
        content: 'Kunci pintu jam 9',
        replyToId: 'o1',
        createdAt: t3,
      );

      // Balasan anggota lain tidak memadamkan
      expect(
        GroupResendMarkerResolver.resolve(
          messages: [origReadable, reqBob, otherReply],
          currentUserId: 'alice',
          isGroup: true,
        ).containsKey('o1'),
        isTrue,
      );

      // Balasan biasa pengirim asli (isi berbeda) tidak memadamkan
      expect(
        GroupResendMarkerResolver.resolve(
          messages: [origReadable, reqBob, senderNormalReply],
          currentUserId: 'alice',
          isGroup: true,
        ).containsKey('o1'),
        isTrue,
      );

      // Kirim ulang identik dari pengirim asli memadamkan penanda di pengirim & pembaca
      expect(
        GroupResendMarkerResolver.resolve(
          messages: [origReadable, reqBob, senderActualResend],
          currentUserId: 'alice',
          isGroup: true,
        ),
        isEmpty,
      );
      expect(
        GroupResendMarkerResolver.resolve(
          messages: [origReadable, reqBob, senderActualResend],
          currentUserId: 'carol',
          isGroup: true,
        ),
        isEmpty,
      );

      // Sisi peminta (original masih sentinel): pesan kirim ulang terbaca memadamkan penanda
      expect(
        GroupResendMarkerResolver.resolve(
          messages: [origSentinel, reqBob, senderActualResend],
          currentUserId: 'bob',
          isGroup: true,
        ),
        isEmpty,
      );
    });

    test('interleaving: dua peminta -> satu penanda, kirim ulang tiba lebih dulu, permintaan baru sesudah kirim ulang', () {
      final orig = msg(
        id: 'o1',
        senderId: 'alice',
        content: 'Lokasi rapat',
        createdAt: t0,
      );
      final reqBob = msg(
        id: 'req-bob',
        senderId: 'bob',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'o1',
        createdAt: t1,
      );
      final reqCarol = msg(
        id: 'req-carol',
        senderId: 'carol',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'o1',
        createdAt: t2,
      );

      // Dua peminta berbeda untuk pesan asli yang sama -> tepat 1 penanda
      final merged = GroupResendMarkerResolver.resolve(
        messages: [orig, reqBob, reqCarol],
        currentUserId: 'alice',
        isGroup: true,
      );
      expect(merged.length, equals(1));
      expect(merged['o1']!.requesterCount, equals(2));
      expect(merged['o1']!.role, equals(GroupResendMarkerRole.senderActionable));

      // Kirim ulang tiba sebelum permintaan ter-render di list (keduanya di batch yang sama)
      final resendBeforeRender = msg(
        id: 'resend-1',
        senderId: 'alice',
        content: 'Lokasi rapat',
        replyToId: 'o1',
        createdAt: t3,
      );
      expect(
        GroupResendMarkerResolver.resolve(
          messages: [orig, resendBeforeRender, reqBob],
          currentUserId: 'bob',
          isGroup: true,
        ),
        isEmpty,
      );

      // Permintaan baru sesudah kirim ulang pertama memunculkan penanda kembali
      final reqAfterResend = msg(
        id: 'req-dave',
        senderId: 'dave',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'o1',
        createdAt: t4,
      );
      final reopened = GroupResendMarkerResolver.resolve(
        messages: [orig, reqBob, resendBeforeRender, reqAfterResend],
        currentUserId: 'dave',
        isGroup: true,
      );
      expect(reopened['o1']?.role, equals(GroupResendMarkerRole.requesterPending));
      expect(reopened['o1']?.requestedByMe, isTrue);
    });

    testWidgets('ChatBubble & GroupResendIndicator menampilkan copy 3 peran dan menyembunyikan Minta kirim ulang sesudah diminta', (tester) async {
      Message? approved;
      final orig = msg(
        id: 'orig-ui',
        senderId: 'alice',
        content: 'Pesan asli',
        createdAt: t0,
      );
      final staleSentinel = msg(
        id: 'orig-stale',
        senderId: 'alice',
        content: GroupE2eeService.unrecoverableCounterSentinel,
        createdAt: DateTime.now().toUtc().subtract(const Duration(minutes: 20)),
      );

      final senderState = GroupResendMarkerState(
        originalMessageId: orig.id,
        role: GroupResendMarkerRole.senderActionable,
        requesterCount: 1,
        requestedByMe: false,
        latestRequestAt: t1,
      );
      final requesterState = GroupResendMarkerState(
        originalMessageId: staleSentinel.id,
        role: GroupResendMarkerRole.requesterPending,
        requesterCount: 1,
        requestedByMe: true,
        latestRequestAt: t1,
      );
      final observerState = GroupResendMarkerState(
        originalMessageId: orig.id,
        role: GroupResendMarkerRole.observerWaiting,
        requesterCount: 1,
        requestedByMe: false,
        latestRequestAt: t1,
      );

      // 1. Pengirim asli
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: orig,
                isMe: true,
                resendMarker: senderState,
                onApproveResend: (m) => approved = m,
              ),
            ),
          ),
        ),
      );
      expect(find.byType(GroupResendIndicator), findsOneWidget);
      expect(find.text('Diminta kirim ulang'), findsOneWidget);
      expect(find.text('Kirim ulang pesan'), findsOneWidget);
      await tester.tap(find.text('Kirim ulang pesan'));
      await tester.pump();
      expect(approved?.id, equals('orig-ui'));

      // 2. Peminta (Minta kirim ulang tersembunyi agar tidak duplikat)
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: staleSentinel,
                isMe: false,
                resendMarker: requesterState,
                onRequestResend: (_) {},
              ),
            ),
          ),
        ),
      );
      expect(
        find.text('Permintaan kirim ulang sudah dikirim'),
        findsOneWidget,
      );
      expect(find.text('Minta kirim ulang'), findsNothing);
      expect(find.text('Kirim ulang pesan'), findsNothing);

      // 3. Anggota lain
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: orig,
                isMe: false,
                resendMarker: observerState,
                onApproveResend: (_) {},
              ),
            ),
          ),
        ),
      );
      expect(find.text('Menunggu pengirim mengirim ulang'), findsOneWidget);
      expect(find.text('Kirim ulang pesan'), findsNothing);

      // Verifikasi dedup di chat_screen.dart
      final screenSrc =
          File('lib/features/chat/screens/chat_screen.dart').readAsStringSync();
      expect(screenSrc, contains('_inFlightResendRequestIds.contains(msg.id)'));
      expect(screenSrc, contains('markers[msg.id]?.requestedByMe == true'));
      expect(screenSrc, contains('replyToId: originalMsg.id'));
    });
  });
}
