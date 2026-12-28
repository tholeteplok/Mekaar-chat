import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/auth/services/session_reset_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    NewDeviceCleanSlateService.instance.clearOnboardingArmed('user-1');
    NewDeviceCleanSlateService.instance.clearOnboardingArmed('user-2');
  });

  group('NewDeviceCleanSlateService', () {
    test('eksekusi urutan ketat: marker -> sweep 1 -> lokal -> ensureIdentity -> sweep 2 -> clear', () async {
      final events = <String>[];
      final t0 = DateTime.utc(2026, 12, 28, 12, 0, 0);
      final clearedAt = DateTime.utc(2026, 12, 28, 12, 0, 1);
      var fetchCount = 0;

      final result = await NewDeviceCleanSlateService.instance.execute(
        userId: 'user-1',
        ports: NewDeviceCleanSlatePorts(
          fetchAllRoomScopes: () async {
            fetchCount++;
            events.add('fetch_$fetchCount');
            if (fetchCount == 1) {
              return const [
                ResetRoomScope(roomId: 'room-private', isGroup: false, otherUserId: 'peer-1'),
                ResetRoomScope(roomId: 'room-group', isGroup: true, otherUserId: null),
              ];
            }
            return const [
              ResetRoomScope(roomId: 'room-private', isGroup: false, otherUserId: 'peer-1'),
              ResetRoomScope(roomId: 'room-group', isGroup: true, otherUserId: null),
              ResetRoomScope(roomId: 'room-new-after-init', isGroup: true, otherUserId: null),
            ];
          },
          fetchServerTimeStrict: () async {
            events.add('server_time');
            return t0;
          },
          markServerRoomReset: (roomId, resetStartedAtUtc) async {
            expect(resetStartedAtUtc, t0);
            events.add('mark_$roomId');
            return RoomResetMarkerResult.cleared(clearedAt);
          },
          deleteLocalRoomMessagesUpTo: (roomId, cutoffUtc) async {
            events.add('del_msg_$roomId');
          },
          clearLocalRoomCacheSummaryUpTo: (roomId, cutoffUtc) async {
            events.add('clear_cache_$roomId');
          },
          deleteLocalRoomCallsUpTo: (roomId, cutoffUtc) async {
            events.add('del_call_$roomId');
          },
          ensureIdentity: () async {
            events.add('ensure_identity');
          },
        ),
      );

      expect(result.completed, isTrue);
      expect(result.clearedRoomCount, 3);
      expect(result.heldRoomCount, 0);

      // Pastikan ensure_identity terjadi setelah sweep 1 selesai dan sebelum sweep 2.
      final idxEnsure = events.indexOf('ensure_identity');
      expect(idxEnsure, greaterThan(events.indexOf('mark_room-private')));
      expect(idxEnsure, greaterThan(events.indexOf('mark_room-group')));
      expect(idxEnsure, greaterThan(events.indexOf('del_msg_room-group')));
      expect(events.indexOf('mark_room-new-after-init'), greaterThan(idxEnsure));

      // Pending marker & arming gate dibersihkan setelah sukses.
      expect(
        await NewDeviceCleanSlateService.instance.hasPendingCleanSlate('user-1'),
        isFalse,
      );
      expect(
        NewDeviceCleanSlateService.instance.isOnboardingArmed('user-1'),
        isFalse,
      );
    });

    test('instal_ulang_grup_tidak_tombstone: room grup ikut ditandai server sebelum identitas baru', () async {
      final markedRooms = <String>[];
      final t0 = DateTime.utc(2026, 12, 28, 13, 0, 0);
      var identityCreated = false;

      final result = await NewDeviceCleanSlateService.instance.execute(
        userId: 'user-1',
        ports: NewDeviceCleanSlatePorts(
          fetchAllRoomScopes: () async => const [
            ResetRoomScope(roomId: 'group-alpha', isGroup: true, otherUserId: null),
          ],
          fetchServerTimeStrict: () async => t0,
          markServerRoomReset: (roomId, resetStartedAtUtc) async {
            expect(identityCreated, isFalse,
                reason: 'Room grup wajib ditandai sebelum identitas E2EE baru dibuat');
            markedRooms.add(roomId);
            return RoomResetMarkerResult.cleared(t0);
          },
          deleteLocalRoomMessagesUpTo: (_, _) async {},
          clearLocalRoomCacheSummaryUpTo: (_, _) async {},
          deleteLocalRoomCallsUpTo: (_, _) async {},
          ensureIdentity: () async {
            identityCreated = true;
          },
        ),
      );

      expect(result.completed, isTrue);
      expect(markedRooms, ['group-alpha']);
      expect(identityCreated, isTrue);
    });

    test('room legal hold dicatat sebagai held tanpa gagal dan tanpa hapus lokal', () async {
      final deletedLocal = <String>[];
      final t0 = DateTime.utc(2026, 12, 28, 14, 0, 0);

      final result = await NewDeviceCleanSlateService.instance.execute(
        userId: 'user-1',
        ports: NewDeviceCleanSlatePorts(
          fetchAllRoomScopes: () async => const [
            ResetRoomScope(roomId: 'room-held', isGroup: true, otherUserId: null),
            ResetRoomScope(roomId: 'room-normal', isGroup: false, otherUserId: 'peer-2'),
          ],
          fetchServerTimeStrict: () async => t0,
          markServerRoomReset: (roomId, _) async {
            if (roomId == 'room-held') {
              return const RoomResetMarkerResult.held();
            }
            return RoomResetMarkerResult.cleared(t0);
          },
          deleteLocalRoomMessagesUpTo: (roomId, _) async => deletedLocal.add(roomId),
          clearLocalRoomCacheSummaryUpTo: (_, _) async {},
          deleteLocalRoomCallsUpTo: (_, _) async {},
          ensureIdentity: () async {},
        ),
      );

      expect(result.completed, isTrue);
      expect(result.hasLegalHoldExclusions, isTrue);
      expect(result.heldRoomCount, 1);
      expect(result.clearedRoomCount, 1);
      expect(deletedLocal, ['room-normal']);
    });

    test('fail-closed saat mark gagal: pending marker tetap ada dan retry memakai timestamp sama', () async {
      final t0 = DateTime.utc(2026, 12, 28, 15, 0, 0);
      final seenTimestamps = <DateTime>[];
      var shouldFail = true;

      final ports = NewDeviceCleanSlatePorts(
        fetchAllRoomScopes: () async => const [
          ResetRoomScope(roomId: 'room-a', isGroup: false, otherUserId: 'p'),
        ],
        fetchServerTimeStrict: () async => t0,
        markServerRoomReset: (roomId, ts) async {
          seenTimestamps.add(ts);
          if (shouldFail) {
            throw StateError('network timeout');
          }
          return RoomResetMarkerResult.cleared(ts);
        },
        deleteLocalRoomMessagesUpTo: (_, _) async {},
        clearLocalRoomCacheSummaryUpTo: (_, _) async {},
        deleteLocalRoomCallsUpTo: (_, _) async {},
        ensureIdentity: () async {},
      );

      final failRes = await NewDeviceCleanSlateService.instance.execute(
        userId: 'user-1',
        ports: ports,
      );
      expect(failRes.completed, isFalse);
      expect(failRes.failedAtRoomId, 'room-a');
      expect(
        await NewDeviceCleanSlateService.instance.hasPendingCleanSlate('user-1'),
        isTrue,
      );

      // Retry tidak mengambil waktu server baru, memakai marker pending.
      shouldFail = false;
      final retryRes = await NewDeviceCleanSlateService.instance.execute(
        userId: 'user-1',
        ports: ports,
      );
      expect(retryRes.completed, isTrue);
      expect(seenTimestamps, [t0, t0]);
      expect(
        await NewDeviceCleanSlateService.instance.hasPendingCleanSlate('user-1'),
        isFalse,
      );
    });

    test('shouldSkipBackgroundIdentityInit true saat armed atau pending', () async {
      expect(
        await NewDeviceCleanSlateService.instance
            .shouldSkipBackgroundIdentityInit('user-2'),
        isFalse,
      );
      NewDeviceCleanSlateService.instance.markOnboardingArmed('user-2');
      expect(
        await NewDeviceCleanSlateService.instance
            .shouldSkipBackgroundIdentityInit('user-2'),
        isTrue,
      );
      NewDeviceCleanSlateService.instance.clearOnboardingArmed('user-2');
      expect(
        await NewDeviceCleanSlateService.instance
            .shouldSkipBackgroundIdentityInit('user-2'),
        isFalse,
      );

      await NewDeviceCleanSlateService.instance.writePendingCleanSlate(
        userId: 'user-2',
        resetStartedAtUtc: DateTime.utc(2026, 12, 28, 16, 0, 0),
      );
      expect(
        await NewDeviceCleanSlateService.instance
            .shouldSkipBackgroundIdentityInit('user-2'),
        isTrue,
      );
    });

    test('struktural: fetchAllUserRoomScopes memakai chat_rooms & room_type', () {
      final repo = File('lib/data/repositories/chat_repository.dart')
          .readAsStringSync();
      expect(repo, isNot(contains('rooms!inner(id, is_group)')));
      expect(repo, contains('chat_rooms!inner(id, room_type)'));
    });

    test('struktural: app_realtime_listener & splash_screen menjaga gerbang onboarding', () {
      final listener = File('lib/features/chat/providers/app_realtime_listener.dart')
          .readAsStringSync();
      expect(listener, contains('shouldSkipBackgroundIdentityInit'));

      final splash = File('lib/features/auth/screens/splash_screen.dart')
          .readAsStringSync();
      expect(splash, contains('shouldShowNewDeviceOnboarding'));
    });
  });
}
