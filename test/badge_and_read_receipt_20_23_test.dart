import 'dart:ui' show AppLifecycleState;

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/screens/chat_screen.dart';

class _FakeChatRepository extends Fake implements ChatRepository {
  List<Map<String, dynamic>> cachedRooms = [];
  List<Map<String, dynamic>> remoteRooms = [];
  bool shouldThrowOnGetRooms = false;
  int getRoomsCallCount = 0;

  @override
  String? get currentUserId => 'user_me';

  @override
  Future<List<Map<String, dynamic>>> getCachedRooms() async =>
      cachedRooms.map((r) => Map<String, dynamic>.from(r)).toList();

  @override
  Future<List<Map<String, dynamic>>> getRooms({
    void Function(List<Map<String, dynamic>>)? onInitialInboxReady,
  }) async {
    getRoomsCallCount++;
    if (shouldThrowOnGetRooms) {
      throw Exception('network unavailable');
    }
    return remoteRooms.map((r) => Map<String, dynamic>.from(r)).toList();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Temuan #20–#23 — Badge Unread, Refresh Resume & Auto-Read Gate', () {
    test(
      'P20-1: burst 3 pesan dengan panggilan ke-2 incrementUnread: false menghasilkan unreadCount == 3 dan menjaga preview terbaru',
      () async {
        final fakeRepo = _FakeChatRepository()
          ..cachedRooms = [
            {
              'id': 'room_1',
              'name': 'Lawan',
              'lastMessage': 'Lama',
              'timestamp': DateTime.parse('2026-12-05T10:00:00Z'),
              'unreadCount': 0,
            },
          ]
          ..remoteRooms = [
            {
              'id': 'room_1',
              'name': 'Lawan',
              'lastMessage': 'Lama',
              'timestamp': DateTime.parse('2026-12-05T10:00:00Z'),
              'unreadCount': 0,
            },
          ];

        final notifier = ChatRoomsNotifier(fakeRepo);
        addTearDown(notifier.dispose);
        await Future<void>.delayed(const Duration(milliseconds: 10));

        final t1 = DateTime.parse('2026-12-05T10:01:00Z');
        final t2 = DateTime.parse('2026-12-05T10:02:00Z');
        final t3 = DateTime.parse('2026-12-05T10:03:00Z');

        // Panggilan ke-1 (0ms) + panggilan ke-2 (preview-only) untuk 3 pesan beruntun
        notifier.updateLastMessageLocally(
          roomId: 'room_1',
          previewText: 'Pesan terenkripsi',
          timestamp: t1,
          isFromOtherUser: true,
          isCurrentlyInRoom: false,
        );
        ChatRoomsNotifier.updateLastMessage(
          notifier,
          roomId: 'room_1',
          previewText: 'Pesan 1',
          timestamp: t1,
          isFromOtherUser: true,
          isCurrentlyInRoom: false,
          incrementUnread: false,
        );

        notifier.updateLastMessageLocally(
          roomId: 'room_1',
          previewText: 'Pesan terenkripsi',
          timestamp: t2,
          isFromOtherUser: true,
          isCurrentlyInRoom: false,
        );
        notifier.updateLastMessageLocally(
          roomId: 'room_1',
          previewText: 'Pesan terenkripsi',
          timestamp: t3,
          isFromOtherUser: true,
          isCurrentlyInRoom: false,
        );

        // Dekripsi pesan ke-3 selesai lebih dulu dari pesan ke-2 (out-of-order)
        ChatRoomsNotifier.updateLastMessage(
          notifier,
          roomId: 'room_1',
          previewText: 'Pesan 3',
          timestamp: t3,
          isFromOtherUser: true,
          isCurrentlyInRoom: false,
          incrementUnread: false,
        );
        ChatRoomsNotifier.updateLastMessage(
          notifier,
          roomId: 'room_1',
          previewText: 'Pesan 2',
          timestamp: t2,
          isFromOtherUser: true,
          isCurrentlyInRoom: false,
          incrementUnread: false,
        );

        final room = notifier.state.value!.first;
        expect(room['unreadCount'], equals(3));
        expect(room['lastMessage'], equals('Pesan 3'));
      },
    );

    test(
      'P22-1: refreshRooms mengembalikan false saat gagal, true saat sukses, dan refreshRoomsIfStale menghormati jeda 30 detik',
      () async {
        final fakeRepo = _FakeChatRepository()
          ..cachedRooms = [
            {
              'id': 'room_1',
              'name': 'Lawan',
              'lastMessage': 'Halo',
              'timestamp': DateTime.parse('2026-12-05T10:00:00Z'),
              'unreadCount': 0,
            },
          ]
          ..shouldThrowOnGetRooms = true;

        final notifier = ChatRoomsNotifier(fakeRepo);
        addTearDown(notifier.dispose);
        await Future<void>.delayed(const Duration(milliseconds: 10));

        fakeRepo.getRoomsCallCount = 0;
        final failedOk = await ChatRoomsNotifier.refreshRoomsWithResult(
          notifier,
          forceLoading: false,
        );
        expect(failedOk, isFalse);
        expect(fakeRepo.getRoomsCallCount, equals(1));

        // Sukses setelah jaringan pulih
        fakeRepo.shouldThrowOnGetRooms = false;
        fakeRepo.remoteRooms = [
          {
            'id': 'room_1',
            'name': 'Lawan',
            'lastMessage': 'Pesan baru saat background',
            'timestamp': DateTime.parse('2026-12-05T10:05:00Z'),
            'unreadCount': 1,
          },
        ];
        final recoveredOk = await ChatRoomsNotifier.refreshRoomsWithResult(
          notifier,
          forceLoading: false,
        );
        expect(recoveredOk, isTrue);
        expect(notifier.state.value!.first['unreadCount'], equals(1));
        expect(fakeRepo.getRoomsCallCount, equals(2));

        // Baru saja refresh: refreshRoomsIfStale tidak memanggil backend lagi
        final skipped = await ChatRoomsNotifier.refreshRoomsIfStale(
          notifier,
          const Duration(seconds: 30),
        );
        expect(skipped, isFalse);
        expect(fakeRepo.getRoomsCallCount, equals(2));

        // Setelah >= 30 detik berlalu: refreshRoomsIfStale memanggil backend
        final futureNow = DateTime.now().add(const Duration(seconds: 31));
        final refreshed = await ChatRoomsNotifier.refreshRoomsIfStale(
          notifier,
          const Duration(seconds: 30),
          now: futureNow,
        );
        expect(refreshed, isTrue);
        expect(fakeRepo.getRoomsCallCount, equals(3));
      },
    );

    test(
      'P23-1: shouldAutoMarkRoomRead hanya mengembalikan true saat mounted, AppLifecycleState.resumed, dan isCurrentRoute == true',
      () {
        expect(
          shouldAutoMarkRoomRead(
            mounted: true,
            lifecycleState: AppLifecycleState.resumed,
            isCurrentRoute: true,
          ),
          isTrue,
        );

        for (final inactiveState in [
          null,
          AppLifecycleState.paused,
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.detached,
        ]) {
          expect(
            shouldAutoMarkRoomRead(
              mounted: true,
              lifecycleState: inactiveState,
              isCurrentRoute: true,
            ),
            isFalse,
          );
        }

        expect(
          shouldAutoMarkRoomRead(
            mounted: true,
            lifecycleState: AppLifecycleState.resumed,
            isCurrentRoute: false,
          ),
          isFalse,
        );
        expect(
          shouldAutoMarkRoomRead(
            mounted: false,
            lifecycleState: AppLifecycleState.resumed,
            isCurrentRoute: true,
          ),
          isFalse,
        );
      },
    );

    test(
      'shouldMarkRoomReadOnDispose mencegah markRead saat Auto-Lock PIN, background, atau sudah pop',
      () {
        expect(
          shouldMarkRoomReadOnDispose(
            didMarkReadOnPop: false,
            isLockScreenActive: false,
            lifecycleState: AppLifecycleState.resumed,
          ),
          isTrue,
        );
        expect(
          shouldMarkRoomReadOnDispose(
            didMarkReadOnPop: false,
            isLockScreenActive: true,
            lifecycleState: AppLifecycleState.resumed,
          ),
          isFalse,
        );
        expect(
          shouldMarkRoomReadOnDispose(
            didMarkReadOnPop: true,
            isLockScreenActive: false,
            lifecycleState: AppLifecycleState.resumed,
          ),
          isFalse,
        );
        for (final inactiveState in [
          null,
          AppLifecycleState.paused,
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.detached,
        ]) {
          expect(
            shouldMarkRoomReadOnDispose(
              didMarkReadOnPop: false,
              isLockScreenActive: false,
              lifecycleState: inactiveState,
            ),
            isFalse,
          );
        }
      },
    );

    test(
      'clampIncomingReadAt memotong future clock skew ke nowUtc dan mempertahankan timestamp valid',
      () {
        final nowUtc = DateTime.parse('2026-12-06T09:00:00Z');
        final skewedFuture = DateTime.parse('2026-12-06T09:05:00Z');
        final validPast = DateTime.parse('2026-12-06T08:58:00Z');

        expect(
          clampIncomingReadAt(skewedFuture, nowUtc: nowUtc),
          equals(nowUtc),
        );
        expect(
          clampIncomingReadAt(validPast, nowUtc: nowUtc),
          equals(validPast),
        );
        expect(
          clampIncomingReadAt(nowUtc, nowUtc: nowUtc),
          equals(nowUtc),
        );
      },
    );
  });
}
