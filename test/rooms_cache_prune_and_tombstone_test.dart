import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, dynamic> _roomMap({
  required String id,
  required String name,
  String roomType = 'direct',
  bool isGroup = false,
  bool isArchived = false,
  String timestamp = '2026-12-21T08:00:00Z',
}) {
  return {
    'id': id,
    'room_id': id,
    'roomType': roomType,
    'room_type': roomType,
    'name': name,
    'chat_name': name,
    'isGroup': isGroup,
    'is_group': isGroup,
    'isArchived': isArchived,
    'is_archived': isArchived,
    'timestamp': timestamp,
  };
}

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
        singleInstance: false,
        onCreate: (database, _) async {
          await database.execute('''
            CREATE TABLE local_rooms_cache (
              room_id TEXT PRIMARY KEY,
              room_type TEXT NOT NULL,
              chat_name TEXT NOT NULL,
              avatar_url TEXT,
              other_user_id TEXT,
              is_guardian INTEGER NOT NULL DEFAULT 0,
              is_muted INTEGER NOT NULL DEFAULT 0,
              is_archived INTEGER NOT NULL DEFAULT 0,
              unread_count INTEGER NOT NULL DEFAULT 0,
              is_group INTEGER NOT NULL DEFAULT 0,
              member_count INTEGER NOT NULL DEFAULT 0,
              scheduled_wipe_mode TEXT DEFAULT 'off',
              scheduled_wipe_time TEXT,
              scheduled_wipe_target_at TEXT,
              local_last_read_at TEXT,
              raw_json TEXT NOT NULL,
              updated_at TEXT NOT NULL
            )
          ''');
        },
      ),
    );
    LocalMessageDatabase.instance.setDatabaseForTest(db, ftsAvailable: false);
  });

  tearDown(() async {
    LocalMessageDatabase.instance.setDatabaseForTest(null);
    await db.close();
  });

  group('Cache room otoritatif (T1, T2, T2b, T3)', () {
    test('grup_dihapus_tidak_muncul_sekilas_setelah_kill', () async {
      final roomA = _roomMap(
        id: 'room-a',
        name: 'Salma',
        timestamp: '2026-12-21T08:01:00Z',
      );
      final groupDeleted = _roomMap(
        id: 'grp-deleted',
        name: 'Grup Lama',
        roomType: 'group',
        isGroup: true,
        timestamp: '2026-12-21T08:02:00Z',
      );

      // Awalnya cache berisi roomA dan grp-deleted.
      await LocalMessageDatabase.instance.saveRoomsCache([roomA, groupDeleted]);
      expect(
        (await LocalMessageDatabase.instance.getCachedRooms())
            .map((r) => r['id'])
            .toSet(),
        equals({'room-a', 'grp-deleted'}),
      );

      // Simulasi penghapusan + snapshot server otoritatif tanpa grp-deleted (T1 + T2).
      await LocalMessageDatabase.instance.deleteCachedRoom('grp-deleted');
      await LocalMessageDatabase.instance.saveRoomsCache([roomA]);

      // Cold start: hasil baca pertama cache tidak boleh memuat grp-deleted.
      final coldStartRooms = await LocalMessageDatabase.instance.getCachedRooms();
      expect(coldStartRooms.map((r) => r['id']).toList(), equals(['room-a']));
    });

    test('T1: prune sebagian dan prune total (snapshot kosong mengosongkan cache)', () async {
      final a = _roomMap(id: 'A', name: 'A');
      final b = _roomMap(id: 'B', name: 'B');

      await LocalMessageDatabase.instance.saveRoomsCache([a, b]);
      expect(
        (await LocalMessageDatabase.instance.getCachedRooms()).length,
        2,
      );

      await LocalMessageDatabase.instance.saveRoomsCache([a]);
      final afterPartial = await LocalMessageDatabase.instance.getCachedRooms();
      expect(afterPartial.map((r) => r['id']).toList(), equals(['A']));

      await LocalMessageDatabase.instance.saveRoomsCache([]);
      final afterEmpty = await LocalMessageDatabase.instance.getCachedRooms();
      expect(afterEmpty, isEmpty);
    });

    test('T1 + T3: metadata wipe & local_last_read_at tetap utuh, arsip & vault tetap tersimpan', () async {
      final targetAt = '2026-12-21T22:00:00.000Z';
      final readAt = '2026-12-21T07:55:00.000Z';

      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(
          id: 'keep-meta',
          name: 'Room Aktif',
        )..addAll({
            'scheduled_wipe_mode': 'daily',
            'scheduled_wipe_time': '22:00:00',
            'scheduled_wipe_target_at': targetAt,
          }),
        _roomMap(
          id: 'archived-room',
          name: 'Arsip',
          isArchived: true,
        ),
        _roomMap(
          id: 'vault-room',
          name: 'Vault',
          roomType: 'guardian',
        ),
        _roomMap(id: 'removed-room', name: 'Terhapus'),
      ]);
      await LocalMessageDatabase.instance.saveRoomLocalLastReadAt(
        'keep-meta',
        DateTime.parse(readAt),
      );

      // Snapshot baru tanpa scheduled_wipe_* untuk keep-meta dan tanpa removed-room.
      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(id: 'keep-meta', name: 'Room Aktif'),
        _roomMap(id: 'archived-room', name: 'Arsip', isArchived: true),
        _roomMap(id: 'vault-room', name: 'Vault', roomType: 'guardian'),
      ]);

      final cachedIds = (await LocalMessageDatabase.instance.getCachedRooms())
          .map((r) => r['id'])
          .toSet();
      expect(cachedIds, equals({'keep-meta', 'archived-room', 'vault-room'}));

      final metaRows = await db.query(
        'local_rooms_cache',
        where: 'room_id = ?',
        whereArgs: ['keep-meta'],
      );
      expect(metaRows.single['scheduled_wipe_mode'], 'daily');
      expect(metaRows.single['scheduled_wipe_time'], '22:00:00');
      expect(metaRows.single['scheduled_wipe_target_at'], targetAt);
      expect(metaRows.single['local_last_read_at'], readAt);
    });

    test('Interleaving T2: kill tepat sesudah deleteCachedRoom sebelum refresh selesai', () async {
      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(id: 'A', name: 'A'),
        _roomMap(id: 'G', name: 'Grup'),
      ]);

      await LocalMessageDatabase.instance.deleteCachedRoom('G');
      // Tidak memanggil saveRoomsCache — simulasi kill sebelum refresh server selesai.
      final cached = await LocalMessageDatabase.instance.getCachedRooms();
      expect(cached.map((r) => r['id']).toList(), equals(['A']));
    });

    test('snapshot_basi_tidak_menghidupkan_room_terhapus', () async {
      final a = _roomMap(id: 'A', name: 'A');
      final g = _roomMap(id: 'G', name: 'Grup Uji', roomType: 'group', isGroup: true);

      await LocalMessageDatabase.instance.saveRoomsCache([a, g]);

      // Fetch snapshot dimulai SEBELUM pengguna menghapus/keluar/membubarkan grup.
      final genBefore = LocalMessageDatabase.instance.currentRoomsCacheGeneration;

      // Pengguna menghapus/keluar/membubarkan grup G sebelum snapshot basi mendarat.
      await LocalMessageDatabase.instance.deleteCachedRoom('G');

      // Snapshot basi yang fetch-nya dimulai di genBefore mendarat sesudah deleteCachedRoom.
      await LocalMessageDatabase.instance.saveRoomsCache(
        [a, g],
        snapshotGeneration: genBefore,
      );

      // Cold start: G tidak boleh hidup kembali.
      final afterStale = await LocalMessageDatabase.instance.getCachedRooms();
      expect(afterStale.map((r) => r['id']).toList(), equals(['A']));

      // Lanjutan: pengguna benar-benar bergabung kembali ke G; snapshot baru dimulai sesudah penghapusan.
      final genAfter = LocalMessageDatabase.instance.currentRoomsCacheGeneration;
      await LocalMessageDatabase.instance.saveRoomsCache(
        [a, g],
        snapshotGeneration: genAfter,
      );

      final afterRejoin = await LocalMessageDatabase.instance.getCachedRooms();
      expect(afterRejoin.map((r) => r['id']).toSet(), equals({'A', 'G'}));
    });

    test('Pemeriksaan struktural: deleteChat/leaveGroup/disbandGroup memanggil deleteCachedRoom dan saveRoomsCache hanya 2 titik penuh', () {
      final repoSrc =
          File('lib/data/repositories/chat_repository.dart').readAsStringSync();

      expect(
        RegExp(r'Future<void> deleteChat[\s\S]{0,250}deleteCachedRoom\(roomId\)')
            .hasMatch(repoSrc),
        isTrue,
      );
      expect(
        RegExp(r'Future<void> leaveGroup[\s\S]{0,350}deleteCachedRoom\(roomId\)')
            .hasMatch(repoSrc),
        isTrue,
      );
      expect(
        RegExp(r'Future<void> disbandGroup[\s\S]{0,350}deleteCachedRoom\(roomId\)')
            .hasMatch(repoSrc),
        isTrue,
      );
      expect(
        RegExp(r'saveRoomsCache\(').allMatches(repoSrc).length,
        2,
      );
    });
  });
}
