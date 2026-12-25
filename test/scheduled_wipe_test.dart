import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/chat/widgets/scheduled_wipe_bottom_sheet.dart';

void main() {
  group('ScheduledWipeResult Unit Tests', () {
    test('Inisialisasi mode off', () {
      const result = ScheduledWipeResult(mode: 'off');
      expect(result.mode, 'off');
      expect(result.time, isNull);
      expect(result.targetAtUtc, isNull);
    });

    test('Inisialisasi mode one_shot dengan time dan target UTC', () {
      final now = DateTime.now().toUtc();
      const time = TimeOfDay(hour: 14, minute: 0);
      final result = ScheduledWipeResult(
        mode: 'one_shot',
        time: time,
        targetAtUtc: now,
      );

      expect(result.mode, 'one_shot');
      expect(result.time?.hour, 14);
      expect(result.time?.minute, 0);
      expect(result.targetAtUtc, now);
    });

    test('Inisialisasi mode daily dengan time dan target UTC', () {
      final now = DateTime.now().toUtc();
      const time = TimeOfDay(hour: 20, minute: 30);
      final result = ScheduledWipeResult(
        mode: 'daily',
        time: time,
        targetAtUtc: now,
      );

      expect(result.mode, 'daily');
      expect(result.time?.hour, 20);
      expect(result.time?.minute, 30);
      expect(result.targetAtUtc, now);
    });
  });

  group('LocalMessageDatabase Scheduled Wipe Persistence & Purge Tests', () {
    const channel = MethodChannel('com.davidmartos96.sqflite_sqlcipher');
    final capturedCalls = <(String method, dynamic args)>[];

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      FlutterSecureStorage.setMockInitialValues({});
      capturedCalls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        capturedCalls.add((call.method, call.arguments));
        switch (call.method) {
          case 'getDatabasesPath':
            return '.';
          case 'openDatabase':
            return 1;
          case 'query':
          case 'rawQuery':
            final sql = (call.arguments as Map?)?['sql']?.toString() ?? '';
            if (sql.contains('scheduled_wipe_mode') &&
                sql.contains("scheduled_wipe_mode != 'off'")) {
              final pastIso = DateTime.now()
                  .toUtc()
                  .subtract(const Duration(minutes: 5))
                  .toIso8601String();
              return {
                'columns': [
                  'room_id',
                  'scheduled_wipe_mode',
                  'scheduled_wipe_time',
                  'scheduled_wipe_target_at',
                ],
                'rows': [
                  ['room_daily_1', 'daily', '12:00:00', pastIso],
                  ['room_oneshot_2', 'one_shot', '12:00:00', pastIso],
                ],
              };
            }
            if (sql.contains('FROM local_rooms_cache') &&
                sql.contains('scheduled_wipe_mode')) {
              final futureIso = DateTime.now()
                  .toUtc()
                  .add(const Duration(hours: 2))
                  .toIso8601String();
              return {
                'columns': [
                  'room_id',
                  'scheduled_wipe_mode',
                  'scheduled_wipe_time',
                  'scheduled_wipe_target_at',
                ],
                'rows': [
                  ['room_keep_wipe', 'daily', '22:00:00', futureIso],
                ],
              };
            }
            return {'columns': <String>[], 'rows': <List<dynamic>>[]};
          case 'batch':
            final ops = (call.arguments as Map?)?['operations'] as List?;
            return List.filled(ops?.length ?? 0, 1);
          case 'delete':
          case 'execute':
          case 'insert':
          case 'update':
          case 'closeDatabase':
            return 1;
          default:
            return null;
        }
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('saveRoomsCache mempertahankan metadata scheduled_wipe jika tidak ada di payload', () async {
      await LocalMessageDatabase.instance.saveRoomsCache([
        {
          'id': 'room_keep_wipe',
          'name': 'Salma',
          'lastMessage': 'Halo',
          'timestamp': DateTime.now().toUtc().toIso8601String(),
        },
      ]);

      final batchCall = capturedCalls.firstWhere((c) => c.$1 == 'batch');
      final ops = (batchCall.$2 as Map)['operations'] as List;
      final insertOp = ops.first as Map;
      final args = insertOp['arguments'] as List;
      expect(args, contains('daily'));
      expect(args, contains('22:00:00'));
    });

    test('purgeExpiredMessages mengeksekusi wipe untuk dueRooms dan memperbarui jadwal one_shot/daily', () async {
      final wipedRooms =
          await LocalMessageDatabase.instance.purgeExpiredMessages();

      expect(wipedRooms, containsAll(['room_daily_1', 'room_oneshot_2']));
      final updateCalls =
          capturedCalls.where((c) => c.$1 == 'update').toList();
      expect(
        updateCalls.any((c) {
          final args = c.$2 as Map;
          return args['sql'].toString().contains('local_rooms_cache') &&
              args['arguments'].toString().contains('off');
        }),
        isTrue,
      );
      expect(
        updateCalls.any((c) {
          final args = c.$2 as Map;
          return args['sql'].toString().contains('local_rooms_cache') &&
              args['arguments'].toString().contains('daily');
        }),
        isTrue,
      );
    });

    test('pembersihan_terjadwal_tidak_menghapus_pesan_sesudah_tenggat_wib', () async {
      final messages = <Map<String, String>>[
        {
          'id': 'msg_before',
          'room_id': 'room_wib',
          'created_at': '2026-12-17T23:00:00.000Z',
        },
        {
          'id': 'msg_after',
          'room_id': 'room_wib',
          'created_at': '2026-12-18T03:00:00.000Z',
        },
      ];
      final calls = <Map<String, String>>[
        {
          'id': 'call_before',
          'room_id': 'room_wib',
          'created_at': '2026-12-17T23:00:00.000Z',
        },
        {
          'id': 'call_after',
          'room_id': 'room_wib',
          'created_at': '2026-12-18T03:00:00.000Z',
        },
      ];

      bool matchesSqlPredicate(
        Map<String, String> row,
        String sql,
        List<dynamic> args,
      ) {
        if (args.length < 2 || row['room_id'] != args[0]) return false;
        final createdAt = row['created_at']!;
        final targetUtc = args[1] as String;
        final hasJuliandayBranch = sql.contains('julianday(');
        if (hasJuliandayBranch) {
          final rowInstant = DateTime.tryParse(createdAt)?.toUtc();
          final targetInstant = DateTime.tryParse(targetUtc)?.toUtc();
          if (rowInstant == null || targetInstant == null) return false;
          return !rowInstant.isAfter(targetInstant);
        }
        return createdAt.compareTo(targetUtc) <= 0;
      }

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        capturedCalls.add((call.method, call.arguments));
        switch (call.method) {
          case 'getDatabasesPath':
            return '.';
          case 'openDatabase':
            return 1;
          case 'delete':
          case 'update':
            final map = call.arguments as Map;
            final sql = map['sql']?.toString() ?? '';
            final args = (map['arguments'] as List?) ?? const [];
            if (sql.contains('DELETE FROM local_messages')) {
              final beforeCount = messages.length;
              messages.removeWhere((r) => matchesSqlPredicate(r, sql, args));
              return beforeCount - messages.length;
            }
            if (sql.contains('DELETE FROM local_calls')) {
              final beforeCount = calls.length;
              calls.removeWhere((r) => matchesSqlPredicate(r, sql, args));
              return beforeCount - calls.length;
            }
            return 1;
          case 'query':
          case 'rawQuery':
            return {'columns': <String>[], 'rows': <List<dynamic>>[]};
          case 'batch':
            final ops = (call.arguments as Map?)?['operations'] as List?;
            return List.filled(ops?.length ?? 0, 1);
          case 'execute':
          case 'insert':
          case 'closeDatabase':
            return 1;
          default:
            return null;
        }
      });

      final targetUtc = DateTime.utc(2026, 12, 18, 0, 0);
      final deletedCount = await LocalMessageDatabase.instance
          .executeRoomScheduledWipeLocal('room_wib', targetUtc);

      expect(deletedCount, 1);
      expect(messages.map((m) => m['id']).toList(), ['msg_after']);
      expect(calls.map((c) => c['id']).toList(), ['call_after']);

      final deleteCalls = capturedCalls
          .where((c) => c.$1 == 'delete' || c.$1 == 'update')
          .map((c) => (c.$2 as Map)['sql'].toString())
          .where((s) => s.contains('DELETE FROM'))
          .toList();
      expect(
        deleteCalls.where((s) => s.contains("LIKE '%Z'")).length,
        2,
      );
    });

    test('pembersihan_terjadwal_offset_tidak_berhenti_di_jam_10', () async {
      final targetUtc = DateTime.parse('2026-12-19T10:00:00.000Z');
      final localBefore = targetUtc
          .toLocal()
          .subtract(const Duration(minutes: 1))
          .toIso8601String();
      final localAfter = targetUtc
          .toLocal()
          .add(const Duration(minutes: 1))
          .toIso8601String();

      List<Map<String, String>> buildRows(String prefix) => [
            {
              'id': '${prefix}_wib_before',
              'room_id': 'room_offset',
              'created_at': '2026-12-19T16:59:00.000+07:00',
            },
            {
              'id': '${prefix}_wib_after',
              'room_id': 'room_offset',
              'created_at': '2026-12-19T17:01:00.000+07:00',
            },
            {
              'id': '${prefix}_utc_before',
              'room_id': 'room_offset',
              'created_at': '2026-12-19T09:59:00.000Z',
            },
            {
              'id': '${prefix}_utc_after',
              'room_id': 'room_offset',
              'created_at': '2026-12-19T10:01:00.000Z',
            },
            {
              'id': '${prefix}_neg_before',
              'room_id': 'room_offset',
              'created_at': '2026-12-19T04:59:00.000-05:00',
            },
            {
              'id': '${prefix}_neg_after',
              'room_id': 'room_offset',
              'created_at': '2026-12-19T05:01:00.000-05:00',
            },
            {
              'id': '${prefix}_local_before',
              'room_id': 'room_offset',
              'created_at': localBefore,
            },
            {
              'id': '${prefix}_local_after',
              'room_id': 'room_offset',
              'created_at': localAfter,
            },
          ];

      final messages = buildRows('msg');
      final calls = buildRows('call');

      bool evalInstantPredicate(
        Map<String, String> row,
        String sql,
        List<dynamic> args,
      ) {
        if (args.length < 2 || row['room_id'] != args[0]) return false;
        final value = row['created_at']!;
        final targetUtcIso = args[1] as String;
        if (sql.contains('julianday(')) {
          final rowInstant = DateTime.tryParse(value)?.toUtc();
          final targetInstant = DateTime.tryParse(targetUtcIso)?.toUtc();
          if (rowInstant == null || targetInstant == null) return false;
          return !rowInstant.isAfter(targetInstant);
        }
        return value.compareTo(targetUtcIso) <= 0;
      }

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        capturedCalls.add((call.method, call.arguments));
        switch (call.method) {
          case 'getDatabasesPath':
            return '.';
          case 'openDatabase':
            return 1;
          case 'delete':
          case 'update':
            final map = call.arguments as Map;
            final sql = map['sql']?.toString() ?? '';
            final args = (map['arguments'] as List?) ?? const [];
            if (sql.contains('DELETE FROM local_messages')) {
              final before = messages.length;
              messages.removeWhere((r) => evalInstantPredicate(r, sql, args));
              return before - messages.length;
            }
            if (sql.contains('DELETE FROM local_calls')) {
              final before = calls.length;
              calls.removeWhere((r) => evalInstantPredicate(r, sql, args));
              return before - calls.length;
            }
            return 1;
          case 'query':
          case 'rawQuery':
            return {'columns': <String>[], 'rows': <List<dynamic>>[]};
          default:
            return 1;
        }
      });

      final deletedCount = await LocalMessageDatabase.instance
          .executeRoomScheduledWipeLocal('room_offset', targetUtc);

      expect(deletedCount, 4);
      expect(
        messages.map((m) => m['id']).toList(),
        ['msg_wib_after', 'msg_utc_after', 'msg_neg_after', 'msg_local_after'],
      );
      expect(
        calls.map((c) => c['id']).toList(),
        [
          'call_wib_after',
          'call_utc_after',
          'call_neg_after',
          'call_local_after',
        ],
      );
    });

    test('purge_expired_messages_offset_dan_null', () async {
      final nowUtc = DateTime.now().toUtc();
      String fmtOffset(DateTime dtUtc, Duration offset) {
        final shifted = dtUtc.add(offset);
        final sign = offset.isNegative ? '-' : '+';
        final absH = offset.inHours.abs().toString().padLeft(2, '0');
        final absM = (offset.inMinutes.abs() % 60).toString().padLeft(2, '0');
        final iso = shifted.toIso8601String();
        final noZ = iso.endsWith('Z') ? iso.substring(0, iso.length - 1) : iso;
        return '$noZ$sign$absH:$absM';
      }

      final rows = <Map<String, String?>>[
        {'id': 'null_row', 'auto_delete_at': null},
        {
          'id': 'wib_before',
          'auto_delete_at': fmtOffset(
            nowUtc.subtract(const Duration(minutes: 5)),
            const Duration(hours: 7),
          ),
        },
        {
          'id': 'wib_after',
          'auto_delete_at': fmtOffset(
            nowUtc.add(const Duration(minutes: 5)),
            const Duration(hours: 7),
          ),
        },
        {
          'id': 'utc_before',
          'auto_delete_at':
              nowUtc.subtract(const Duration(minutes: 5)).toIso8601String(),
        },
        {
          'id': 'utc_after',
          'auto_delete_at':
              nowUtc.add(const Duration(minutes: 5)).toIso8601String(),
        },
        {
          'id': 'neg_before',
          'auto_delete_at': fmtOffset(
            nowUtc.subtract(const Duration(minutes: 5)),
            const Duration(hours: -5),
          ),
        },
        {
          'id': 'neg_after',
          'auto_delete_at': fmtOffset(
            nowUtc.add(const Duration(minutes: 5)),
            const Duration(hours: -5),
          ),
        },
        {
          'id': 'local_before',
          'auto_delete_at': nowUtc
              .toLocal()
              .subtract(const Duration(minutes: 5))
              .toIso8601String(),
        },
        {
          'id': 'local_after',
          'auto_delete_at': nowUtc
              .toLocal()
              .add(const Duration(minutes: 5))
              .toIso8601String(),
        },
      ];

      bool evalPurge(Map<String, String?> row, String sql, List<dynamic> args) {
        final value = row['auto_delete_at'];
        if (value == null || args.isEmpty) return false;
        final targetUtcIso = args[0] as String;
        if (sql.contains('julianday(')) {
          final rowInstant = DateTime.tryParse(value)?.toUtc();
          final targetInstant = DateTime.tryParse(targetUtcIso)?.toUtc();
          if (rowInstant == null || targetInstant == null) return false;
          return !rowInstant.isAfter(targetInstant);
        }
        return value.compareTo(targetUtcIso) <= 0;
      }

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        final map = call.arguments as Map?;
        final sql = map?['sql']?.toString() ?? '';
        final args = (map?['arguments'] as List?) ?? const [];
        switch (call.method) {
          case 'getDatabasesPath':
            return '.';
          case 'openDatabase':
            return 1;
          case 'query':
          case 'rawQuery':
            if (sql.contains('FROM local_messages') &&
                sql.contains('auto_delete_at IS NOT NULL')) {
              final matched = rows
                  .where((r) => evalPurge(r, sql, args))
                  .map((r) => [r['id']])
                  .toList();
              return {'columns': ['id'], 'rows': matched};
            }
            return {'columns': <String>[], 'rows': <List<dynamic>>[]};
          case 'delete':
          case 'update':
            if (sql.contains('DELETE FROM local_messages') &&
                sql.contains('auto_delete_at IS NOT NULL')) {
              final before = rows.length;
              rows.removeWhere((r) => evalPurge(r, sql, args));
              return before - rows.length;
            }
            return 1;
          default:
            return 1;
        }
      });

      await LocalMessageDatabase.instance.purgeExpiredMessages();

      expect(
        rows.map((r) => r['id']).toList(),
        ['null_row', 'wib_after', 'utc_after', 'neg_after', 'local_after'],
      );
    });

    test('struktural_local_message_database_pakai_julianday_tanpa_like_plus', () {
      final src = File(
        'lib/data/services/local_message_database.dart',
      ).readAsStringSync();
      expect(src.contains("LIKE '%+%'"), isFalse);
      expect(src.contains('julianday('), isTrue);
    });
  });

  group('Scheduled Wipe Server Sync, Daily Preservation & Migration 184', () {
    const channel = MethodChannel('com.davidmartos96.sqflite_sqlcipher');

    test('executeRoomScheduledWipe mempertahankan mode daily (+1 hari), mereset one_shot ke off, dan menahan LEGAL_HOLD_BLOCKED', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      FlutterSecureStorage.setMockInitialValues({});
      final updates = <Map<String, dynamic>>[];
      var deletedMessagesCount = 0;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        final map = call.arguments as Map?;
        final sql = map?['sql']?.toString() ?? '';
        switch (call.method) {
          case 'getDatabasesPath':
            return '.';
          case 'openDatabase':
            return 1;
          case 'update':
            if (sql.contains('local_rooms_cache')) {
              final args = (map?['arguments'] as List?) ?? const [];
              updates.add({'sql': sql, 'args': args});
            } else if (sql.contains('DELETE FROM local_messages')) {
              deletedMessagesCount++;
            }
            return 1;
          case 'delete':
            if (sql.contains('local_messages')) {
              deletedMessagesCount++;
            }
            return 1;
          case 'query':
          case 'rawQuery':
            return {'columns': <String>[], 'rows': <List<dynamic>>[]};
          default:
            return 1;
        }
      });

      final repo = ChatRepository(SupabaseService());
      final pastTarget = DateTime.now().toUtc().subtract(
        const Duration(minutes: 2),
      );

      // 1. Legal Hold menolak -> lokal TIDAK dihapus dan jadwal TIDAK diubah
      final holdRes = await repo.executeRoomScheduledWipe(
        'room_hold',
        mode: 'daily',
        timeString: '12:00:00',
        targetAtUtc: pastTarget,
        rpcOverride: (_) async => throw Exception(
          'LEGAL_HOLD_BLOCKED: peserta dalam penahanan hukum',
        ),
      );
      expect(holdRes.outcome, RoomDeletionOutcome.heldByLegalHold);
      expect(deletedMessagesCount, 0);
      expect(updates, isEmpty);

      // 2. Daily sukses -> mode tetap 'daily', target maju > nowUtc
      final dailyRes = await repo.executeRoomScheduledWipe(
        'room_daily_ok',
        mode: 'daily',
        timeString: '12:00:00',
        targetAtUtc: pastTarget,
        rpcOverride: (_) async => 4,
      );
      expect(dailyRes.outcome, RoomDeletionOutcome.completed);
      expect(dailyRes.deletedCount, 4);
      expect(deletedMessagesCount, greaterThanOrEqualTo(1));
      expect(updates, isNotEmpty);
      final dailyArgs = updates.last['args'] as List;
      expect(dailyArgs, contains('daily'));
      expect(dailyArgs, contains('12:00:00'));
      final nextTarget = DateTime.parse(dailyArgs[2] as String).toUtc();
      expect(nextTarget.isAfter(DateTime.now().toUtc()), isTrue);

      // 3. One-shot sukses -> mode direset ke 'off'
      final oneShotRes = await repo.executeRoomScheduledWipe(
        'room_oneshot_ok',
        mode: 'one_shot',
        timeString: '12:00:00',
        targetAtUtc: pastTarget,
        rpcOverride: (_) async => 2,
      );
      expect(oneShotRes.outcome, RoomDeletionOutcome.completed);
      final oneShotArgs = updates.last['args'] as List;
      expect(oneShotArgs, contains('off'));
    });

    test('struktural migrasi 184, probe cron 184, dan ChatRepository.purgeExpiredMessages', () {
      final mig184 = File(
        'supabase/migrations/184_speed_up_purge_expired_messages_cron.sql',
      ).readAsStringSync();
      expect(mig184, contains('purge_expired_messages_job'));
      expect(mig184, contains('*/1 * * * *'));
      expect(mig184, isNot(contains('GRANT EXECUTE ON FUNCTION public.purge_expired_messages()')));

      final probe184 = File(
        'supabase/probes/probe_purge_cron_184.sql',
      ).readAsStringSync();
      expect(probe184, contains('01_cron_job_every_minute'));
      expect(probe184, contains('02_purge_rpc_still_locked_from_authenticated'));
      expect(probe184, contains('03_execute_room_scheduled_wipe_callable_by_authenticated'));

      final repoSrc = File(
        'lib/data/repositories/chat_repository.dart',
      ).readAsStringSync();
      final purgeIdx = repoSrc.indexOf('Future<int> purgeExpiredMessages(');
      final purgeSlice = repoSrc.substring(purgeIdx, purgeIdx + 2600);
      expect(purgeSlice, contains('getDueScheduledWipeRooms(now)'));
      expect(purgeSlice, contains('executeRoomScheduledWipe('));
      expect(
        purgeSlice,
        contains('executeScheduledWipesLocally: !SupabaseService.isInitialized'),
      );

      final ctrlSrc = File(
        'lib/features/chat/controllers/chat_screen_controller.dart',
      ).readAsStringSync();
      final resumeIdx = ctrlSrc.indexOf('void resumeBackgroundTimers()');
      final resumeSlice = ctrlSrc.substring(resumeIdx, resumeIdx + 260);
      expect(resumeSlice, contains('scheduleWipeTimer();'));
    });

    test('regresi multi-caller leapfrog (migrasi 191) dan cutoff lokal presisi', () {
      final mig191 = File(
        'supabase/migrations/191_harden_execute_room_scheduled_wipe_idempotent.sql',
      ).readAsStringSync();
      expect(mig191, contains('FOR UPDATE'));
      expect(mig191, contains('v_target_at > now()'));
      expect(mig191, contains('created_at <= v_target_at'));
      expect(mig191, contains('WHILE v_next_target <= now()'));
      expect(mig191, contains('LEGAL_HOLD_BLOCKED'));

      final probe191 = File(
        'supabase/probes/probe_scheduled_wipe_idempotent_191.sql',
      ).readAsStringSync();
      expect(probe191, contains('01_first_due_call_wipes_before_cutoff_and_advances_1_day'));
      expect(probe191, contains('02_repeat_calls_no_leapfrog_and_preserve_new_messages'));
      expect(probe191, contains('03_one_shot_resets_to_off_and_repeat_call_is_noop'));
      expect(probe191, contains('04_daily_overdue_multi_day_jumps_to_nearest_future_cycle'));
      expect(probe191, contains('05_legal_hold_blocks_without_advancing_target'));

      final repoSrc = File(
        'lib/data/repositories/chat_repository.dart',
      ).readAsStringSync();
      final execIdx = repoSrc.indexOf('executeRoomScheduledWipe(\n    String roomId');
      expect(execIdx, greaterThanOrEqualTo(0));
      final execSlice = repoSrc.substring(execIdx, execIdx + 3200);
      expect(execSlice, contains('executeRoomScheduledWipeLocal('));
      expect(execSlice, isNot(contains('deleteRoomMessages(roomId)')));
    });
  });
}
