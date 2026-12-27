import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _StubSupabaseClient extends Fake implements SupabaseClient {}

class _StubSupabaseService implements SupabaseService {
  @override
  String? get currentUserId => 'user_me';

  @override
  SupabaseClient get client => _StubSupabaseClient();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const sqlChannel = MethodChannel('com.davidmartos96.sqflite_sqlcipher');

  late List<Map<String, Object?>> fakeMessageRows;

  List<Map<String, Object?>> buildSampleRows({
    required String roomId,
    required int count,
    String? oldestKeyword,
  }) {
    final baseUtc = DateTime.parse('2026-12-06T00:00:00Z');
    return List<Map<String, Object?>>.generate(count, (index) {
      final number = index + 1;
      final id = 'msg_${number.toString().padLeft(4, '0')}';
      final ts = baseUtc.add(Duration(seconds: index)).toIso8601String();
      final content = (number == 1 && oldestKeyword != null)
          ? 'Pesan awal berisi $oldestKeyword spesial'
          : 'Pesan ke-$number dalam riwayat obrolan';
      return <String, Object?>{
        'id': id,
        'room_id': roomId,
        'sender_id': number.isEven ? 'user_me' : 'user_other',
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
        'created_at': ts,
        'updated_at': ts,
        'is_encrypted': 0,
        'is_forwarded': 0,
      };
    });
  }

  Map<String, dynamic> handleLocalMessagesQuery(
    String sql,
    List<dynamic> args,
  ) {
    final roomId = args.isNotEmpty ? args[0]?.toString() : null;

    if (sql.contains('LOWER(content) LIKE ?')) {
      final rawPattern = args.length > 1 ? args[1]?.toString() ?? '' : '';
      final needle = rawPattern.replaceAll('%', '').toLowerCase();
      final matches = fakeMessageRows
          .where(
            (r) =>
                r['room_id'] == roomId &&
                (r['is_deleted'] as int? ?? 0) == 0 &&
                (r['is_silent_deleted'] as int? ?? 0) == 0 &&
                (r['content'] as String? ?? '').toLowerCase().contains(needle),
          )
          .toList()
        ..sort(
          (a, b) => DateTime.parse(
            a['created_at'] as String,
          ).compareTo(DateTime.parse(b['created_at'] as String)),
        );
      return <String, dynamic>{
        'columns': <String>['created_at'],
        'rows': matches.isEmpty
            ? <List<Object?>>[]
            : <List<Object?>>[
                <Object?>[matches.first['created_at']],
              ],
      };
    }

    DateTime? beforeUtc;
    if ((sql.contains('created_at < ?') ||
            sql.contains('julianday(created_at) < julianday(?)')) &&
        args.length > 1) {
      beforeUtc = DateTime.tryParse(args[1].toString())?.toUtc();
    }

    var rows = fakeMessageRows
        .where(
          (r) =>
              r['room_id'] == roomId &&
              (r['is_silent_deleted'] as int? ?? 0) == 0 &&
              (beforeUtc == null ||
                  DateTime.parse(
                    r['created_at'] as String,
                  ).toUtc().isBefore(beforeUtc)),
        )
        .toList();

    final isDesc = RegExp(
      r'ORDER\s+BY\s+.*DESC',
      caseSensitive: false,
    ).hasMatch(sql);
    rows.sort((a, b) {
      final ta = DateTime.parse(a['created_at'] as String).toUtc();
      final tb = DateTime.parse(b['created_at'] as String).toUtc();
      return isDesc ? tb.compareTo(ta) : ta.compareTo(tb);
    });

    final limitMatch = RegExp(r'LIMIT\s+(\d+)', caseSensitive: false).firstMatch(
      sql,
    );
    if (limitMatch != null) {
      final limit = int.tryParse(limitMatch.group(1) ?? '');
      if (limit != null && rows.length > limit) {
        rows = rows.take(limit).toList();
      }
    }

    if (rows.isEmpty) {
      return <String, dynamic>{'columns': <String>[], 'rows': <List<Object?>>[]};
    }

    final columns = rows.first.keys.toList();
    return <String, dynamic>{
      'columns': columns,
      'rows': rows.map((r) => columns.map((c) => r[c]).toList()).toList(),
    };
  }

  setUp(() async {
    fakeMessageRows = <Map<String, Object?>>[];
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
            return handleLocalMessagesQuery(sql, args);
          }
          return <String, dynamic>{
            'columns': <String>[],
            'rows': <List<Object?>>[],
          };
        case 'delete':
        case 'execute':
        case 'insert':
        case 'update':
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

  group('Batch 3 — A3 Pagination Riwayat Room (Window 300 Pesan)', () {
    test(
      'LocalMessageDatabase DB 1.000 pesan: query awal = 300 terbaru ASC & paging cursor menelusuri seluruh halaman hingga pesan #1',
      () async {
        const roomId = 'room_1000_db';
        fakeMessageRows = buildSampleRows(
          roomId: roomId,
          count: 1000,
          oldestKeyword: 'kata_kunci_tertua_unik',
        );

        // 1. Muat awal 300 pesan terbaru (msg_0701 .. msg_1000) terurut ASC
        final page1 = await LocalMessageDatabase.instance.getMessagesForRoom(
          roomId,
          limit: 300,
        );
        expect(page1.length, equals(300));
        expect(page1.first.id, equals('msg_0701'));
        expect(page1.last.id, equals('msg_1000'));

        // 2. Halaman ke-2 (msg_0401 .. msg_0700)
        final page2 = await LocalMessageDatabase.instance.getMessagesForRoom(
          roomId,
          limit: 300,
          beforeCreatedAt: page1.first.createdAt,
        );
        expect(page2.length, equals(300));
        expect(page2.first.id, equals('msg_0401'));
        expect(page2.last.id, equals('msg_0700'));

        // 3. Halaman ke-3 (msg_0101 .. msg_0400)
        final page3 = await LocalMessageDatabase.instance.getMessagesForRoom(
          roomId,
          limit: 300,
          beforeCreatedAt: page2.first.createdAt,
        );
        expect(page3.length, equals(300));
        expect(page3.first.id, equals('msg_0101'));
        expect(page3.last.id, equals('msg_0400'));

        // 4. Halaman ke-4 sisa 100 pesan (msg_0001 .. msg_0100)
        final page4 = await LocalMessageDatabase.instance.getMessagesForRoom(
          roomId,
          limit: 300,
          beforeCreatedAt: page3.first.createdAt,
        );
        expect(page4.length, equals(100));
        expect(page4.first.id, equals('msg_0001'));
        expect(page4.last.id, equals('msg_0100'));

        // 5. Sudah habis
        final page5 = await LocalMessageDatabase.instance.getMessagesForRoom(
          roomId,
          limit: 300,
          beforeCreatedAt: page4.first.createdAt,
        );
        expect(page5, isEmpty);

        // 6. Pencarian kata kunci di pesan tertua #1 terdeteksi di SQLite
        final matchCreatedAt = await LocalMessageDatabase.instance
            .findOldestMatchingMessageCreatedAt(
              roomId,
              'kata_kunci_tertua_unik',
            );
        expect(matchCreatedAt, equals(page4.first.createdAt.toUtc()));
      },
    );

    test(
      'ChatRepository DB 1.000 pesan: pool awal = 300, loadOlderMessages menambah ke 600, dan ensureMessageLoaded mencapai pesan #1 tanpa celah',
      () async {
        const roomId = 'room_1000_repo';
        fakeMessageRows = buildSampleRows(roomId: roomId, count: 1000);

        final repo = ChatRepository(_StubSupabaseService());
        final batches = <List<Message>>[];
        final sub = repo.streamMessages(roomId).listen(batches.add);
        repo.markRoomHistoryMetadataKnownForTest(roomId);
        addTearDown(() async {
          await sub.cancel();
          repo.clearSessionCaches();
        });

        await Future<void>.delayed(const Duration(milliseconds: 50));

        // Pool awal wajib tepat 300 terbaru
        final pool = repo.activeRoomMessagePools[roomId];
        expect(pool, isNotNull);
        expect(pool!.length, equals(300));
        expect(pool.containsKey('msg_1000'), isTrue);
        expect(pool.containsKey('msg_0701'), isTrue);
        expect(pool.containsKey('msg_0001'), isFalse);
        expect(repo.hasMoreOlderMessages(roomId), isTrue);

        // Muat 1 halaman tambahan -> pool = 600
        final added = await repo.loadOlderMessages(roomId);
        expect(added, equals(300));
        expect(pool.length, equals(600));
        expect(pool.containsKey('msg_0401'), isTrue);
        expect(repo.hasMoreOlderMessages(roomId), isTrue);

        // Jump ke pesan #1 tertua di luar jendela -> memuat seluruh halaman antara (pool = 1000)
        final target = await repo.ensureMessageLoaded(roomId, 'msg_0001');
        expect(target, isNotNull);
        expect(target!.id, equals('msg_0001'));
        expect(pool.length, equals(1000));
        expect(repo.hasMoreOlderMessages(roomId), isFalse);
      },
    );

    test(
      'ChatRepository DB 1.000 pesan: loadOlderMessagesForSearch memuat halaman sampai kata kunci di pesan #1 ditemukan',
      () async {
        const roomId = 'room_1000_search';
        fakeMessageRows = buildSampleRows(
          roomId: roomId,
          count: 1000,
          oldestKeyword: 'sandi_rahasia_halaman_satu',
        );

        final repo = ChatRepository(_StubSupabaseService());
        final sub = repo.streamMessages(roomId).listen((_) {});
        repo.markRoomHistoryMetadataKnownForTest(roomId);
        addTearDown(() async {
          await sub.cancel();
          repo.clearSessionCaches();
        });

        await Future<void>.delayed(const Duration(milliseconds: 50));

        final pool = repo.activeRoomMessagePools[roomId]!;
        expect(pool.length, equals(300));
        expect(pool.containsKey('msg_0001'), isFalse);

        final totalAdded = await repo.loadOlderMessagesForSearch(
          roomId,
          'sandi_rahasia_halaman_satu',
        );
        expect(totalAdded, equals(700));
        expect(pool.length, equals(1000));
        expect(pool.containsKey('msg_0001'), isTrue);
      },
    );

    test(
      'Room dengan <= 300 pesan (120 pesan) tetap memuat seluruh 120 pesan tanpa mengubah perilaku',
      () async {
        const roomId = 'room_120_repo';
        fakeMessageRows = buildSampleRows(roomId: roomId, count: 120);

        final repo = ChatRepository(_StubSupabaseService());
        final sub = repo.streamMessages(roomId).listen((_) {});
        repo.markRoomHistoryMetadataKnownForTest(roomId);
        addTearDown(() async {
          await sub.cancel();
          repo.clearSessionCaches();
        });

        await Future<void>.delayed(const Duration(milliseconds: 50));

        final pool = repo.activeRoomMessagePools[roomId]!;
        expect(pool.length, equals(120));
        expect(pool.containsKey('msg_0001'), isTrue);
        expect(pool.containsKey('msg_0120'), isTrue);
        expect(repo.hasMoreOlderMessages(roomId), isFalse);
      },
    );
  });
}
