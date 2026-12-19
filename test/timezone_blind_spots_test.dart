import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/call_model.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Database db;

  setUpAll(() {
    sqfliteFfiInit();
  });

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (database, _) async {
          await database.execute('''
            CREATE TABLE test_rows (
              id TEXT PRIMARY KEY,
              created_at TEXT,
              auto_delete_at TEXT
            )
          ''');
        },
      ),
    );
  });

  tearDown(() async {
    await db.close();
  });

  group('BS-1 — Bukti engine SQLite asli untuk format Z, offset ±HH:MM, 6-digit, dan baris korup', () {
    test('bs1_sqlite_asli_hapus_tidak_menghapus_korup_dan_pencarian_tetap_tampil', () async {
      final targetUtc = DateTime.parse('2026-12-19T10:00:00.000000Z');
      await db.insert('test_rows', {
        'id': 'wib_before',
        'created_at': '2026-12-19T16:59:59.123456+07:00',
        'auto_delete_at': '2026-12-19T16:59:59.123456+07:00',
      });
      await db.insert('test_rows', {
        'id': 'wib_exact',
        'created_at': '2026-12-19T17:00:00.000000+07:00',
        'auto_delete_at': '2026-12-19T17:00:00.000000+07:00',
      });
      await db.insert('test_rows', {
        'id': 'wib_after',
        'created_at': '2026-12-19T17:00:00.123456+07:00',
        'auto_delete_at': '2026-12-19T17:00:00.123456+07:00',
      });
      await db.insert('test_rows', {
        'id': 'utc_before_6d',
        'created_at': '2026-12-19T09:59:59.654321Z',
        'auto_delete_at': '2026-12-19T09:59:59.654321Z',
      });
      await db.insert('test_rows', {
        'id': 'utc_after_6d',
        'created_at': '2026-12-19T10:00:00.654321Z',
        'auto_delete_at': '2026-12-19T10:00:00.654321Z',
      });
      await db.insert('test_rows', {
        'id': 'neg_before',
        'created_at': '2026-12-19T04:59:00.000000-05:00',
        'auto_delete_at': '2026-12-19T04:59:00.000000-05:00',
      });
      await db.insert('test_rows', {
        'id': 'neg_after',
        'created_at': '2026-12-19T05:01:00.000000-05:00',
        'auto_delete_at': '2026-12-19T05:01:00.000000-05:00',
      });
      await db.insert('test_rows', {
        'id': 'corrupt_z',
        'created_at': '2026-99-99T99:99:99Z',
        'auto_delete_at': '2026-99-99T99:99:99Z',
      });
      await db.insert('test_rows', {
        'id': 'corrupt_offset',
        'created_at': 'bukan-tanggal+07:00',
        'auto_delete_at': 'bukan-tanggal+07:00',
      });
      await db.insert('test_rows', {
        'id': 'null_auto_delete',
        'created_at': '2026-12-19T10:05:00.000000Z',
        'auto_delete_at': null,
      });

      // 1. Pencarian: baris belum kedaluwarsa, NULL, DAN korup wajib tampil
      final (searchSql, searchArgs) =
          LocalMessageDatabase.buildSearchNotExpiredWhereForTest(
        'auto_delete_at',
        targetUtc,
      );
      final searchRows = await db.query(
        'test_rows',
        columns: ['id'],
        where: searchSql,
        whereArgs: searchArgs,
      );
      final searchIds = searchRows.map((r) => r['id'] as String).toSet();
      expect(
        searchIds,
        equals({
          'wib_after',
          'utc_after_6d',
          'neg_after',
          'corrupt_z',
          'corrupt_offset',
          'null_auto_delete',
        }),
      );

      // 2. Jalur hapus (<= targetUtc): baris korup & NULL tidak ikut terhapus
      final (delSql, delArgs) = LocalMessageDatabase.buildInstantWhereForTest(
        'auto_delete_at',
        '<=',
        targetUtc,
      );
      await db.delete(
        'test_rows',
        where: 'auto_delete_at IS NOT NULL AND $delSql',
        whereArgs: delArgs,
      );
      final remaining = await db.query('test_rows', columns: ['id']);
      final remainingIds = remaining.map((r) => r['id'] as String).toSet();
      expect(
        remainingIds,
        equals({
          'wib_after',
          'utc_after_6d',
          'neg_after',
          'corrupt_z',
          'corrupt_offset',
          'null_auto_delete',
        }),
      );
    });
  });

  group('BS-2 — CallModel.toJson UTC & urutan panggilan instant', () {
    test('bs2_call_model_to_json_seragam_utc_dan_urutan_instant', () async {
      final localTime = DateTime.parse('2026-12-19T17:00:00+07:00').toLocal();
      final model = CallModel(
        id: 'call_utc_check',
        roomId: 'room_1',
        callerId: 'u1',
        receiverId: 'u2',
        callType: 'voice',
        status: 'ended',
        startedAt: localTime,
        endedAt: localTime.add(const Duration(minutes: 2)),
        createdAt: localTime,
        updatedAt: localTime.add(const Duration(minutes: 2)),
      );
      final json = model.toJson();
      expect((json['created_at'] as String).endsWith('Z'), isTrue);
      expect((json['updated_at'] as String).endsWith('Z'), isTrue);
      expect((json['started_at'] as String).endsWith('Z'), isTrue);
      expect((json['ended_at'] as String).endsWith('Z'), isTrue);

      await db.insert('test_rows', {
        'id': 'c_middle_utc',
        'created_at': '2026-12-19T10:00:00.000Z',
      });
      await db.insert('test_rows', {
        'id': 'c_oldest_wib',
        'created_at': '2026-12-19T16:30:00.000+07:00', // 09:30Z
      });
      await db.insert('test_rows', {
        'id': 'c_newest_neg',
        'created_at': '2026-12-19T05:30:00.000-05:00', // 10:30Z
      });

      final rows = await db.query(
        'test_rows',
        columns: ['id'],
        orderBy: LocalMessageDatabase.buildInstantOrderByForTest(
          'created_at',
          descending: false,
        ),
      );
      expect(
        rows.map((r) => r['id']).toList(),
        ['c_oldest_wib', 'c_middle_utc', 'c_newest_neg'],
      );
    });
  });

  group('BS-3 — Urutan & kursor pagination pesan sebagai instant', () {
    test('bs3_kursor_dan_urutan_pesan_campuran_offset_akurat', () async {
      await db.insert('test_rows', {
        'id': 'm1_0900z',
        'created_at': '2026-12-19T16:00:00.000+07:00', // 09:00Z
      });
      await db.insert('test_rows', {
        'id': 'm2_0930z',
        'created_at': '2026-12-19T09:30:00.000Z',
      });
      await db.insert('test_rows', {
        'id': 'm3_1000z',
        'created_at': '2026-12-19T05:00:00.000-05:00', // 10:00Z
      });
      await db.insert('test_rows', {
        'id': 'm4_1030z',
        'created_at': '2026-12-19T17:30:00.000+07:00', // 10:30Z
      });

      final cursor = DateTime.parse('2026-12-19T10:15:00.000Z');
      final (cursorSql, cursorArgs) =
          LocalMessageDatabase.buildInstantWhereForTest(
        'created_at',
        '<',
        cursor,
      );
      final page = await db.query(
        'test_rows',
        columns: ['id'],
        where: cursorSql,
        whereArgs: cursorArgs,
        orderBy: LocalMessageDatabase.buildInstantOrderByForTest(
          'created_at',
          descending: true,
        ),
        limit: 2,
      );
      expect(page.map((r) => r['id']).toList(), ['m3_1000z', 'm2_0930z']);
    });
  });

  group('BS-4 — Batas desain cabang lokal tanpa penanda zona', () {
    test('bs4_baris_lokal_tanpa_penanda_dibandingkan_jam_dinding_aktif', () async {
      final targetUtc = DateTime.parse('2026-12-19T10:00:00.000Z');
      final localBefore = targetUtc
          .toLocal()
          .subtract(const Duration(minutes: 1))
          .toIso8601String();
      final localAfter = targetUtc
          .toLocal()
          .add(const Duration(minutes: 1))
          .toIso8601String();

      await db.insert('test_rows', {
        'id': 'local_before',
        'created_at': localBefore,
      });
      await db.insert('test_rows', {
        'id': 'local_after',
        'created_at': localAfter,
      });

      final (sql, args) = LocalMessageDatabase.buildInstantWhereForTest(
        'created_at',
        '<=',
        targetUtc,
      );
      final matched = await db.query(
        'test_rows',
        columns: ['id'],
        where: sql,
        whereArgs: args,
      );
      expect(matched.map((r) => r['id']).toList(), ['local_before']);
    });
  });

  group('BS-5 — Pemeriksaan struktural jalur tulis UTC berpenanda Z', () {
    test('bs5_jalur_tulis_created_at_dan_auto_delete_at_selalu_toUtc', () {
      final callModelSrc = File('lib/data/models/call_model.dart')
          .readAsStringSync();
      for (final field in [
        "'started_at': startedAt?.toUtc().toIso8601String()",
        "'ended_at': endedAt?.toUtc().toIso8601String()",
        "'created_at': createdAt.toUtc().toIso8601String()",
        "'updated_at': updatedAt.toUtc().toIso8601String()",
      ]) {
        expect(callModelSrc, contains(field));
      }

      final dbSrc = File('lib/data/services/local_message_database.dart')
          .readAsStringSync();
      expect(
        dbSrc,
        contains("'auto_delete_at': m.autoDeleteAt?.toUtc().toIso8601String()"),
      );
      expect(
        dbSrc,
        contains("'created_at': m.createdAt.toUtc().toIso8601String()"),
      );
      expect(
        dbSrc,
        contains(
          "{'auto_delete_at': targetUtc?.toUtc().toIso8601String()}",
        ),
      );
    });
  });
}
