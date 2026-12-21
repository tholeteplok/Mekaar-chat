import 'dart:async';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/repositories/screen_protection_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';

class _FakeScreenProtectionRepository extends ScreenProtectionRepository {
  _FakeScreenProtectionRepository({
    required this.participantStream,
    required this.roomStream,
  }) : super(SupabaseService());

  final Stream<List<Map<String, dynamic>>> participantStream;
  final Stream<List<Map<String, dynamic>>> roomStream;

  RoomScreenProtection nextState = const RoomScreenProtection(
    effective: true,
    callerEnabled: true,
    protectorCount: 0,
    participantCount: 0,
    lastChange: null,
  );
  int getRoomStateCalls = 0;

  @override
  Future<RoomScreenProtection> getRoomState(String roomId) async {
    getRoomStateCalls++;
    return nextState;
  }

  @override
  Future<void> setRoomPreference(String roomId, bool enabled) async {
    nextState = RoomScreenProtection(
      effective: enabled,
      callerEnabled: enabled,
      protectorCount: 0,
      participantCount: 0,
      lastChange: DateTime.parse('2026-12-21T12:00:00Z'),
    );
  }

  @override
  Stream<void> watchRoomChanges(String roomId) {
    return ScreenProtectionRepository.mergeRoomChangeStreams(
      participantRows: participantStream,
      roomRows: roomStream,
    );
  }
}

class _FakeNativeScreenProtection extends NativeScreenProtection {
  final List<bool> calls = [];

  @override
  Future<void> setEnabled(bool enabled) async {
    calls.add(enabled);
  }
}

Future<void> _pumpMicrotasks() =>
    Future<void>.delayed(const Duration(milliseconds: 20));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('Kebijakan proteksi layar tingkat room untuk grup (Migrasi 170)', () {
    test('admin_menonaktifkan_proteksi_grup_berlaku_untuk_anggota_v1', () async {
      final participantCtrl =
          StreamController<List<Map<String, dynamic>>>.broadcast();
      final roomCtrl = StreamController<List<Map<String, dynamic>>>.broadcast();
      addTearDown(() async {
        await participantCtrl.close();
        await roomCtrl.close();
      });

      final repo = _FakeScreenProtectionRepository(
        participantStream: participantCtrl.stream,
        roomStream: roomCtrl.stream,
      );
      final native = _FakeNativeScreenProtection();
      final controller = ScreenProtectionController(
        repository: repo,
        native: native,
      );
      addTearDown(controller.dispose);

      await controller.enterRoom('grp-mixed-1');
      expect(controller.stateFor('grp-mixed-1').effective, isTrue);
      expect(controller.stateFor('grp-mixed-1').callerEnabled, isTrue);
      expect(controller.stateFor('grp-mixed-1').protectorCount, 0);
      expect(controller.stateFor('grp-mixed-1').participantCount, 0);
      expect(
        controller.stateFor('grp-mixed-1').statusLabel,
        'Proteksi ruang aktif',
      );

      // Snapshot awal (proteksi aktif).
      roomCtrl.add([
        {
          'id': 'grp-mixed-1',
          'name': 'Grup Campuran',
          'screenshot_protection_enabled': true,
          'screenshot_protection_updated_at': '2026-12-21T11:00:00Z',
        },
      ]);
      await _pumpMicrotasks();

      // Admin menonaktifkan proteksi grup.
      repo.nextState = RoomScreenProtection(
        effective: false,
        callerEnabled: false,
        protectorCount: 0,
        participantCount: 0,
        lastChange: DateTime.parse('2026-12-21T12:00:00Z'),
      );
      roomCtrl.add([
        {
          'id': 'grp-mixed-1',
          'name': 'Grup Campuran',
          'screenshot_protection_enabled': false,
          'screenshot_protection_updated_at': '2026-12-21T12:00:00Z',
        },
      ]);
      await _pumpMicrotasks();

      final offState = controller.stateFor('grp-mixed-1');
      expect(offState.effective, isFalse);
      expect(offState.callerEnabled, isFalse);
      expect(offState.protectorCount, 0);
      expect(offState.participantCount, 0);
      expect(offState.statusLabel, 'Proteksi ruang aktif');
      expect(native.calls.last, isFalse);

      // Admin mengaktifkan kembali proteksi grup.
      repo.nextState = RoomScreenProtection(
        effective: true,
        callerEnabled: true,
        protectorCount: 0,
        participantCount: 0,
        lastChange: DateTime.parse('2026-12-21T12:01:00Z'),
      );
      roomCtrl.add([
        {
          'id': 'grp-mixed-1',
          'name': 'Grup Campuran',
          'screenshot_protection_enabled': true,
          'screenshot_protection_updated_at': '2026-12-21T12:01:00Z',
        },
      ]);
      await _pumpMicrotasks();

      final onState = controller.stateFor('grp-mixed-1');
      expect(onState.effective, isTrue);
      expect(onState.callerEnabled, isTrue);
      expect(onState.protectorCount, 0);
      expect(onState.participantCount, 0);
      expect(onState.statusLabel, 'Proteksi ruang aktif');
      expect(native.calls.last, isTrue);
    });

    test('Interleaving: perubahan di antara refresh awal enterRoom dan snapshot pertama tidak tertelan skip(1)', () async {
      final participantCtrl =
          StreamController<List<Map<String, dynamic>>>.broadcast();
      final roomCtrl = StreamController<List<Map<String, dynamic>>>.broadcast();
      addTearDown(() async {
        await participantCtrl.close();
        await roomCtrl.close();
      });

      final repo = _FakeScreenProtectionRepository(
        participantStream: participantCtrl.stream,
        roomStream: roomCtrl.stream,
      );
      final native = _FakeNativeScreenProtection();
      final controller = ScreenProtectionController(
        repository: repo,
        native: native,
      );
      addTearDown(controller.dispose);

      // refresh() awal mengembalikan effective = true.
      await controller.enterRoom('grp-race-1');
      expect(repo.getRoomStateCalls, 1);
      expect(controller.stateFor('grp-race-1').effective, isTrue);

      // Admin mematikan tepat sebelum snapshot langganan pertama tiba.
      repo.nextState = RoomScreenProtection(
        effective: false,
        callerEnabled: false,
        protectorCount: 0,
        participantCount: 0,
        lastChange: DateTime.parse('2026-12-21T12:05:00Z'),
      );
      roomCtrl.add([
        {
          'id': 'grp-race-1',
          'screenshot_protection_enabled': false,
          'screenshot_protection_updated_at': '2026-12-21T12:05:00Z',
        },
      ]);
      await _pumpMicrotasks();

      // Snapshot pertama wajib langsung memicu refresh dan tidak tertelan.
      expect(repo.getRoomStateCalls, 2);
      expect(controller.stateFor('grp-race-1').effective, isFalse);
      expect(native.calls.last, isFalse);
    });

    test('Filter signature chat_rooms: perubahan kolom non-proteksi tidak memicu refresh RPC', () async {
      final participantCtrl =
          StreamController<List<Map<String, dynamic>>>.broadcast();
      final roomCtrl = StreamController<List<Map<String, dynamic>>>.broadcast();
      addTearDown(() async {
        await participantCtrl.close();
        await roomCtrl.close();
      });

      final repo = _FakeScreenProtectionRepository(
        participantStream: participantCtrl.stream,
        roomStream: roomCtrl.stream,
      );
      final native = _FakeNativeScreenProtection();
      final controller = ScreenProtectionController(
        repository: repo,
        native: native,
      );
      addTearDown(controller.dispose);

      await controller.enterRoom('grp-sig-1');
      final baseCalls = repo.getRoomStateCalls;

      roomCtrl.add([
        {
          'id': 'grp-sig-1',
          'name': 'Nama Awal',
          'burn_on_exit': false,
          'auto_delete_minutes': 0,
          'is_announcement_only': false,
          'screenshot_protection_enabled': true,
          'screenshot_protection_updated_at': '2026-12-21T11:00:00Z',
        },
      ]);
      await _pumpMicrotasks();
      final afterFirstSnapshot = repo.getRoomStateCalls;
      expect(afterFirstSnapshot, baseCalls + 1);

      // Ubah berbagai kolom non-proteksi.
      roomCtrl.add([
        {
          'id': 'grp-sig-1',
          'name': 'Nama Baru',
          'burn_on_exit': true,
          'auto_delete_minutes': 60,
          'is_announcement_only': true,
          'screenshot_protection_enabled': true,
          'screenshot_protection_updated_at': '2026-12-21T11:00:00Z',
        },
      ]);
      await _pumpMicrotasks();
      expect(repo.getRoomStateCalls, afterFirstSnapshot);
    });

    test('Interleaving dua admin berlawanan dan anggota baru bergabung pada grup nonaktif', () async {
      final participantCtrl =
          StreamController<List<Map<String, dynamic>>>.broadcast();
      final roomCtrl = StreamController<List<Map<String, dynamic>>>.broadcast();
      addTearDown(() async {
        await participantCtrl.close();
        await roomCtrl.close();
      });

      final repo = _FakeScreenProtectionRepository(
        participantStream: participantCtrl.stream,
        roomStream: roomCtrl.stream,
      );
      final native = _FakeNativeScreenProtection();
      final controller = ScreenProtectionController(
        repository: repo,
        native: native,
      );
      addTearDown(controller.dispose);

      await controller.enterRoom('grp-concurrent-1');

      // Admin 1 menonaktifkan (t1), lalu Admin 2 mengaktifkan (t2 > t1) — yang terakhir menang.
      repo.nextState = RoomScreenProtection(
        effective: false,
        callerEnabled: false,
        protectorCount: 0,
        participantCount: 0,
        lastChange: DateTime.parse('2026-12-21T12:10:00Z'),
      );
      roomCtrl.add([
        {
          'id': 'grp-concurrent-1',
          'screenshot_protection_enabled': false,
          'screenshot_protection_updated_at': '2026-12-21T12:10:00Z',
        },
      ]);
      await _pumpMicrotasks();
      expect(controller.stateFor('grp-concurrent-1').effective, isFalse);

      repo.nextState = RoomScreenProtection(
        effective: true,
        callerEnabled: true,
        protectorCount: 0,
        participantCount: 0,
        lastChange: DateTime.parse('2026-12-21T12:10:01Z'),
      );
      roomCtrl.add([
        {
          'id': 'grp-concurrent-1',
          'screenshot_protection_enabled': true,
          'screenshot_protection_updated_at': '2026-12-21T12:10:01Z',
        },
      ]);
      await _pumpMicrotasks();
      expect(controller.stateFor('grp-concurrent-1').effective, isTrue);

      // Admin menonaktifkan lalu anggota baru bergabung dengan default baris peserta true.
      repo.nextState = RoomScreenProtection(
        effective: false,
        callerEnabled: false,
        protectorCount: 0,
        participantCount: 0,
        lastChange: DateTime.parse('2026-12-21T12:11:00Z'),
      );
      roomCtrl.add([
        {
          'id': 'grp-concurrent-1',
          'screenshot_protection_enabled': false,
          'screenshot_protection_updated_at': '2026-12-21T12:11:00Z',
        },
      ]);
      await _pumpMicrotasks();
      participantCtrl.add([
        {
          'profile_id': 'new-member',
          'screenshot_protection_enabled': true,
          'screenshot_protection_updated_at': '2026-12-21T12:12:00Z',
        },
      ]);
      await _pumpMicrotasks();
      expect(controller.stateFor('grp-concurrent-1').effective, isFalse);
      expect(controller.stateFor('grp-concurrent-1').callerEnabled, isFalse);
    });

    test('Pembatalan stream gabungan membatalkan kedua langganan di bawahnya', () async {
      var participantCanceled = false;
      var roomCanceled = false;

      final participantCtrl = StreamController<List<Map<String, dynamic>>>(
        onCancel: () {
          participantCanceled = true;
        },
      );
      final roomCtrl = StreamController<List<Map<String, dynamic>>>(
        onCancel: () {
          roomCanceled = true;
        },
      );

      final merged = ScreenProtectionRepository.mergeRoomChangeStreams(
        participantRows: participantCtrl.stream,
        roomRows: roomCtrl.stream,
      );
      final sub = merged.listen((_) {});
      await _pumpMicrotasks();
      expect(participantCanceled, isFalse);
      expect(roomCanceled, isFalse);

      await sub.cancel();
      expect(participantCanceled, isTrue);
      expect(roomCanceled, isTrue);
    });

    test('Pemeriksaan struktural: kontrak migrasi 170 dan tidak ada tulis langsung ke chat_rooms', () {
      final migrationSrc = File(
        'supabase/migrations/170_group_room_level_screenshot_protection.sql',
      ).readAsStringSync();

      expect(migrationSrc.contains('ALTER TABLE public.chat_rooms'), isTrue);
      expect(migrationSrc.contains('COALESCE(agg.effective_enabled, TRUE)'), isTrue);
      expect(migrationSrc.contains('bool_or(rp.screenshot_protection_enabled)'), isTrue);
      expect(migrationSrc.contains('SECURITY DEFINER'), isTrue);
      expect(migrationSrc.contains('SET search_path = public, pg_temp'), isTrue);
      expect(migrationSrc.contains("ERRCODE = '42501'"), isTrue);
      expect(migrationSrc.contains("ERRCODE = 'P0002'"), isTrue);
      expect(migrationSrc.contains('IF p_enabled IS NULL THEN'), isTrue);
      expect(migrationSrc.contains('0::BIGINT'), isTrue);
      expect(
        migrationSrc.contains(
          'REVOKE ALL ON FUNCTION public.set_room_screenshot_protection(UUID, BOOLEAN) FROM PUBLIC, anon;',
        ),
        isTrue,
      );
      expect(
        migrationSrc.contains(
          'GRANT EXECUTE ON FUNCTION public.set_room_screenshot_protection(UUID, BOOLEAN) TO authenticated;',
        ),
        isTrue,
      );
      expect(
        migrationSrc.contains(
          'REVOKE ALL ON FUNCTION public.get_room_screenshot_protection(UUID) FROM PUBLIC, anon;',
        ),
        isTrue,
      );
      expect(
        migrationSrc.contains(
          'GRANT EXECUTE ON FUNCTION public.get_room_screenshot_protection(UUID) TO authenticated;',
        ),
        isTrue,
      );
      final sqlWithoutComments = migrationSrc
          .split('\n')
          .where((line) => !line.trimLeft().startsWith('--'))
          .join('\n');
      expect(sqlWithoutComments.toUpperCase().contains('DROP FUNCTION'), isFalse);

      // Pastikan tidak ada jalur klien yang menulis screenshot_protection_enabled langsung ke chat_rooms.
      final libFiles = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'));
      for (final file in libFiles) {
        final content = file.readAsStringSync();
        expect(
          RegExp(
            r"from\('chat_rooms'\)\s*\.\s*(insert|update|upsert)\([\s\S]{0,250}screenshot_protection_enabled",
          ).hasMatch(content),
          isFalse,
          reason:
              'Tidak boleh menulis kebijakan langsung ke chat_rooms di ${file.path}',
        );
      }
    });
  });
}
