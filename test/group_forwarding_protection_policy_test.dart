import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/repositories/forwarding_protection_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/chat/providers/forwarding_protection_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeForwardingProtectionRepository
    extends ForwardingProtectionRepository {
  _FakeForwardingProtectionRepository({
    required this.participantStream,
    required this.roomStream,
  }) : super(SupabaseService());

  final Stream<List<Map<String, dynamic>>> participantStream;
  final Stream<List<Map<String, dynamic>>> roomStream;

  RoomForwardingProtection nextState = const RoomForwardingProtection(
    effective: false,
    callerEnabled: false,
    protectorCount: 0,
    participantCount: 0,
    lastChange: null,
  );
  int getRoomStateCalls = 0;

  @override
  Future<RoomForwardingProtection> getRoomState(String roomId) async {
    getRoomStateCalls++;
    return nextState;
  }

  @override
  Future<void> setRoomPreference(String roomId, bool enabled) async {
    nextState = RoomForwardingProtection(
      effective: enabled,
      callerEnabled: enabled,
      protectorCount: 0,
      participantCount: 0,
      lastChange: DateTime.parse('2026-12-21T13:20:00Z'),
    );
  }

  @override
  Stream<void> watchRoomChanges(String roomId) {
    return ForwardingProtectionRepository.mergeRoomChangeStreams(
      participantRows: participantStream,
      roomRows: roomStream,
    );
  }
}

Future<void> _pumpAsync() =>
    Future<void>.delayed(const Duration(milliseconds: 20));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Kebijakan larangan teruskan tingkat room untuk grup (Migrasi 171)', () {
    test('admin_mengubah_larangan_teruskan_grup_berlaku_untuk_anggota_v1', () async {
      final participantCtrl =
          StreamController<List<Map<String, dynamic>>>.broadcast();
      final roomCtrl = StreamController<List<Map<String, dynamic>>>.broadcast();
      addTearDown(() async {
        await participantCtrl.close();
        await roomCtrl.close();
      });

      final repo = _FakeForwardingProtectionRepository(
        participantStream: participantCtrl.stream,
        roomStream: roomCtrl.stream,
      );
      final controller = ForwardingProtectionController(repository: repo);
      addTearDown(controller.dispose);

      await controller.enterRoom('grp-fwd-1');
      expect(controller.stateFor('grp-fwd-1').effective, isFalse);
      expect(controller.stateFor('grp-fwd-1').callerEnabled, isFalse);
      expect(controller.stateFor('grp-fwd-1').protectorCount, 0);
      expect(controller.stateFor('grp-fwd-1').participantCount, 0);

      // Snapshot awal (off).
      roomCtrl.add([
        {
          'id': 'grp-fwd-1',
          'name': 'Grup Campuran',
          'forwarding_protection_enabled': false,
          'forwarding_protection_updated_at': '2026-12-21T13:00:00Z',
        },
      ]);
      await _pumpAsync();

      // Owner/admin mengaktifkan larangan teruskan.
      repo.nextState = RoomForwardingProtection(
        effective: true,
        callerEnabled: true,
        protectorCount: 0,
        participantCount: 0,
        lastChange: DateTime.parse('2026-12-21T13:20:00Z'),
      );
      roomCtrl.add([
        {
          'id': 'grp-fwd-1',
          'name': 'Grup Campuran',
          'forwarding_protection_enabled': true,
          'forwarding_protection_updated_at': '2026-12-21T13:20:00Z',
        },
      ]);
      await _pumpAsync();

      final onState = controller.stateFor('grp-fwd-1');
      expect(onState.effective, isTrue);
      expect(onState.callerEnabled, isTrue);
      expect(onState.protectorCount, 0);
      expect(onState.participantCount, 0);

      // Owner/admin menonaktifkan kembali.
      repo.nextState = RoomForwardingProtection(
        effective: false,
        callerEnabled: false,
        protectorCount: 0,
        participantCount: 0,
        lastChange: DateTime.parse('2026-12-21T13:21:00Z'),
      );
      roomCtrl.add([
        {
          'id': 'grp-fwd-1',
          'name': 'Grup Campuran',
          'forwarding_protection_enabled': false,
          'forwarding_protection_updated_at': '2026-12-21T13:21:00Z',
        },
      ]);
      await _pumpAsync();

      final offState = controller.stateFor('grp-fwd-1');
      expect(offState.effective, isFalse);
      expect(offState.callerEnabled, isFalse);
      expect(offState.protectorCount, 0);
      expect(offState.participantCount, 0);
    });

    test('Interleaving: perubahan di antara refresh awal enterRoom dan snapshot pertama tidak tertelan skip(1)', () async {
      final participantCtrl =
          StreamController<List<Map<String, dynamic>>>.broadcast();
      final roomCtrl = StreamController<List<Map<String, dynamic>>>.broadcast();
      addTearDown(() async {
        await participantCtrl.close();
        await roomCtrl.close();
      });

      final repo = _FakeForwardingProtectionRepository(
        participantStream: participantCtrl.stream,
        roomStream: roomCtrl.stream,
      );
      final controller = ForwardingProtectionController(repository: repo);
      addTearDown(controller.dispose);

      await controller.enterRoom('grp-fwd-race');
      expect(repo.getRoomStateCalls, 1);
      expect(controller.stateFor('grp-fwd-race').effective, isFalse);

      // Admin menyalakan tepat sebelum snapshot pertama tiba.
      repo.nextState = RoomForwardingProtection(
        effective: true,
        callerEnabled: true,
        protectorCount: 0,
        participantCount: 0,
        lastChange: DateTime.parse('2026-12-21T13:25:00Z'),
      );
      roomCtrl.add([
        {
          'id': 'grp-fwd-race',
          'forwarding_protection_enabled': true,
          'forwarding_protection_updated_at': '2026-12-21T13:25:00Z',
        },
      ]);
      await _pumpAsync();

      expect(repo.getRoomStateCalls, 2);
      expect(controller.stateFor('grp-fwd-race').effective, isTrue);
      expect(controller.stateFor('grp-fwd-race').callerEnabled, isTrue);
    });

    test('Filter signature chat_rooms: perubahan kolom non-proteksi tidak memicu refresh RPC', () async {
      final participantCtrl =
          StreamController<List<Map<String, dynamic>>>.broadcast();
      final roomCtrl = StreamController<List<Map<String, dynamic>>>.broadcast();
      addTearDown(() async {
        await participantCtrl.close();
        await roomCtrl.close();
      });

      final repo = _FakeForwardingProtectionRepository(
        participantStream: participantCtrl.stream,
        roomStream: roomCtrl.stream,
      );
      final controller = ForwardingProtectionController(repository: repo);
      addTearDown(controller.dispose);

      await controller.enterRoom('grp-fwd-sig');
      final baseCalls = repo.getRoomStateCalls;

      roomCtrl.add([
        {
          'id': 'grp-fwd-sig',
          'name': 'Nama Awal',
          'screenshot_protection_enabled': true,
          'burn_on_exit': false,
          'auto_delete_minutes': 0,
          'forwarding_protection_enabled': false,
          'forwarding_protection_updated_at': '2026-12-21T13:00:00Z',
        },
      ]);
      await _pumpAsync();
      final afterFirstSnapshot = repo.getRoomStateCalls;
      expect(afterFirstSnapshot, baseCalls + 1);

      roomCtrl.add([
        {
          'id': 'grp-fwd-sig',
          'name': 'Nama Baru',
          'screenshot_protection_enabled': false,
          'burn_on_exit': true,
          'auto_delete_minutes': 60,
          'forwarding_protection_enabled': false,
          'forwarding_protection_updated_at': '2026-12-21T13:00:00Z',
        },
      ]);
      await _pumpAsync();
      expect(repo.getRoomStateCalls, afterFirstSnapshot);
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

      final merged = ForwardingProtectionRepository.mergeRoomChangeStreams(
        participantRows: participantCtrl.stream,
        roomRows: roomCtrl.stream,
      );
      final sub = merged.listen((_) {});
      await _pumpAsync();
      expect(participantCanceled, isFalse);
      expect(roomCanceled, isFalse);

      await sub.cancel();
      expect(participantCanceled, isTrue);
      expect(roomCanceled, isTrue);
    });

    test('Pemeriksaan struktural: kontrak migrasi 171 dan tidak ada tulis langsung ke chat_rooms', () {
      final migrationSrc = File(
        'supabase/migrations/171_group_room_level_forwarding_protection.sql',
      ).readAsStringSync();

      expect(migrationSrc.contains('ALTER TABLE public.chat_rooms'), isTrue);
      expect(migrationSrc.contains('DEFAULT FALSE'), isTrue);
      expect(migrationSrc.contains('COALESCE(agg.effective_enabled, FALSE)'), isTrue);
      expect(migrationSrc.contains('bool_or(rp.forwarding_protection_enabled)'), isTrue);
      expect(migrationSrc.contains('SECURITY DEFINER'), isTrue);
      expect(migrationSrc.contains('SET search_path = public, pg_temp'), isTrue);
      expect(migrationSrc.contains("ERRCODE = '42501'"), isTrue);
      expect(migrationSrc.contains("ERRCODE = 'P0002'"), isTrue);
      expect(migrationSrc.contains("ERRCODE = '22004'"), isTrue);
      expect(migrationSrc.contains('IF p_enabled IS NULL THEN'), isTrue);
      expect(migrationSrc.contains('0::BIGINT'), isTrue);
      expect(
        migrationSrc.contains(
          'REVOKE ALL ON FUNCTION public.set_room_forwarding_protection(UUID, BOOLEAN) FROM PUBLIC, anon;',
        ),
        isTrue,
      );
      expect(
        migrationSrc.contains(
          'GRANT EXECUTE ON FUNCTION public.set_room_forwarding_protection(UUID, BOOLEAN) TO authenticated;',
        ),
        isTrue,
      );
      expect(
        migrationSrc.contains(
          'REVOKE ALL ON FUNCTION public.get_room_forwarding_protection(UUID) FROM PUBLIC, anon;',
        ),
        isTrue,
      );
      expect(
        migrationSrc.contains(
          'GRANT EXECUTE ON FUNCTION public.get_room_forwarding_protection(UUID) TO authenticated;',
        ),
        isTrue,
      );

      final sqlWithoutComments = migrationSrc
          .split('\n')
          .where((line) => !line.trimLeft().startsWith('--'))
          .join('\n');
      expect(sqlWithoutComments.toUpperCase().contains('DROP FUNCTION'), isFalse);

      final libFiles = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'));
      for (final file in libFiles) {
        final content = file.readAsStringSync();
        expect(
          RegExp(
            r"from\('chat_rooms'\)\s*\.\s*(insert|update|upsert)\([\s\S]{0,250}forwarding_protection_enabled",
          ).hasMatch(content),
          isFalse,
          reason:
              'Tidak boleh menulis kebijakan langsung ke chat_rooms di ${file.path}',
        );
      }
    });
  });
}
