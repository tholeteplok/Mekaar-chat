import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/services/notification_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/private_vault_dialogs.dart';
import 'package:mekaar_chat/main.dart' as app_main;

class _FakePinSetAuthRepository extends Fake implements AuthRepository {}

class _FakePinSetAuthNotifier extends AuthNotifier {
  _FakePinSetAuthNotifier() : super(_FakePinSetAuthRepository()) {
    state = AuthState(isLoading: false, isPinSet: true);
  }
}

class _FakeContactsNotifier
    extends StateNotifier<AsyncValue<List<ContactItem>>>
    implements ContactsNotifier {
  _FakeContactsNotifier(List<ContactItem> contacts)
      : super(AsyncValue.data(contacts));

  @override
  Future<void> refreshContacts({bool forceLoading = false}) async {}

  @override
  Future<void> addContact(String contactUserId, {String? aliasName}) async {}

  @override
  Future<void> updateVaultStatus(
    String contactUserId,
    bool isVaulted, {
    int vaultSlot = 1,
  }) async {}

  @override
  Future<DeleteContactResult> deleteContact(
    String contactUserId, {
    ContactHistoryDeleteMode historyMode = ContactHistoryDeleteMode.selfOnly,
  }) async =>
      DeleteContactResult(deleted: true, historyMode: historyMode);
}

class _FakeChatRoomsNotifier
    extends StateNotifier<AsyncValue<List<Map<String, dynamic>>>>
    implements ChatRoomsNotifier {
  _FakeChatRoomsNotifier(List<Map<String, dynamic>> rooms)
      : super(AsyncValue.data(rooms));

  @override
  Future<void> refreshRooms({bool forceLoading = false}) async {}

  @override
  Future<void> reloadFromLocalCache({bool syncRemoteInBackground = true}) async {}

  @override
  Future<String> getOrCreateRoom(
    String otherUserId,
    String type, {
    bool screenshotEnabled = true,
  }) async =>
      'dummy-room';

  @override
  void updateLastMessageLocally({
    required String roomId,
    required String previewText,
    required DateTime timestamp,
    required bool isFromOtherUser,
    required bool isCurrentlyInRoom,
    bool isSending = false,
  }) {}

  @override
  void updateOtherLastReadLocally(String roomId, DateTime readAt) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Wave 2 — N-10: Pending Route Queue & Cold-Start Buffering', () {
    setUp(() {
      app_main.debugResetColdStartRoutes();
    });

    tearDown(() {
      app_main.debugResetColdStartRoutes();
    });

    test('AutoLockController menjaga antrean beberapa rute dengan deduplikasi target', () {
      final controller = AutoLockController();

      const routeRoomA1 = NotificationRoute(
        type: NotificationRouteType.message,
        roomId: 'room-a',
        chatName: 'A',
      );
      const routeRoomB = NotificationRoute(
        type: NotificationRouteType.message,
        roomId: 'room-b',
        chatName: 'B',
      );
      const routeRoomA2 = NotificationRoute(
        type: NotificationRouteType.message,
        roomId: 'room-a',
        chatName: 'A-updated',
      );
      const routeSos = NotificationRoute(
        type: NotificationRouteType.sos,
        sessionId: 'sos-1',
      );

      controller.setPendingRoute(routeRoomA1);
      controller.setPendingRoute(routeRoomB);
      controller.setPendingRoute(routeRoomA2);
      controller.setPendingRoute(routeSos);

      final queued = controller.pendingNotificationRoutes;
      expect(queued.length, 3);
      expect(queued[0].roomId, 'room-b');
      expect(queued[1].chatName, 'A-updated');
      expect(queued[2].sessionId, 'sos-1');

      // Mengonsumsi berurutan lalu mengosongkan antrean
      final consumed = controller.consumePendingRoutes();
      expect(consumed.length, 3);
      expect(controller.pendingNotificationRoutes, isEmpty);
      expect(controller.pendingNotificationRoute, isNull);
    });

    test('consumePendingRoutes di sesi guest mengonsumsi utuh lalu resolver menyaring vault menjadi chatListSilent', () {
      final controller = AutoLockController();
      controller.setPendingRoute(
        const NotificationRoute(
          type: NotificationRouteType.message,
          roomId: 'vault-room',
        ),
      );
      controller.setPendingRoute(
        const NotificationRoute(
          type: NotificationRouteType.call,
          callId: 'call-1',
          roomId: 'vault-room',
          callerId: 'caller-1',
        ),
      );

      final consumed = controller.consumePendingRoutes();
      expect(consumed.length, 2);
      expect(controller.pendingNotificationRoutes, isEmpty);

      const guestGate = SessionVisibilityGate(
        isDuress: false,
        isGuest: true,
        vaultedRoomIds: {'vault-room'},
        vaultedUserIds: {'caller-1'},
      );
      expect(
        NotificationService.resolvePostUnlockNotificationTarget(
          route: consumed[0],
          gate: guestGate,
        ),
        PostUnlockRouteTarget.chatListSilent,
      );
      expect(
        NotificationService.resolvePostUnlockNotificationTarget(
          route: consumed[1],
          gate: guestGate,
        ),
        PostUnlockRouteTarget.chatListSilent,
      );

      const visibleRoute = NotificationRoute(
        type: NotificationRouteType.message,
        roomId: 'visible-room',
        otherUserId: 'visible-user',
      );
      expect(
        NotificationService.resolvePostUnlockNotificationTarget(
          route: visibleRoute,
          gate: guestGate,
        ),
        PostUnlockRouteTarget.openRoute,
      );
    });

    test('markAppUnlocked membersihkan status layar PIN dan timer pause', () {
      final controller = AutoLockController();
      controller.markPinScreenActive(true);
      controller.onAppPaused();
      expect(controller.isLockScreenActive, isTrue);

      controller.markAppUnlocked();
      expect(controller.isLockScreenActive, isFalse);
    });

    test('handleNotificationRoute menampung rute cold-start saat Navigator belum siap', () {
      expect(app_main.debugColdStartPendingRouteCount, 0);

      app_main.handleNotificationRoute(
        const NotificationRoute(
          type: NotificationRouteType.message,
          roomId: 'room-cold-1',
        ),
      );
      app_main.handleNotificationRoute(
        const NotificationRoute(
          type: NotificationRouteType.sos,
          sessionId: 'sos-cold-2',
        ),
      );

      expect(app_main.debugColdStartPendingRouteCount, 2);
    });
  });

  group('Wave 2 — N-12: Isolasi Penyamaran Kontak Vault Multi-Slot', () {
    test('Membuka satu slot tidak membuka penyamaran kontak di slot lain', () {
      final createdAt = DateTime.utc(2026, 12, 2, 10, 0);
      final slot1Contact = ContactItem(
        id: 'c-1',
        contactUserId: 'u-slot1',
        username: 'rahasia1',
        displayName: 'Rahasia 1',
        createdAt: createdAt,
        isVaulted: true,
        vaultSlot: 1,
      );
      final slot2Contact = ContactItem(
        id: 'c-2',
        contactUserId: 'u-slot2',
        username: 'rahasia2',
        displayName: 'Rahasia 2',
        createdAt: createdAt,
        isVaulted: true,
        vaultSlot: 2,
      );

      final container = ProviderContainer(
        overrides: [
          userContactsProvider.overrideWith(
            (_) => _FakeContactsNotifier([slot1Contact, slot2Contact]),
          ),
          chatRoomsProvider.overrideWith((_) => _FakeChatRoomsNotifier([])),
        ],
      );
      addTearDown(container.dispose);

      // Buka hanya slot 1
      container.read(unlockedVaultSlotsProvider.notifier).state = {1};
      final cloaked = container.read(cloakedContactUserIdsProvider);

      expect(cloaked.contains('u-slot1'), isFalse);
      expect(cloaked.contains('u-slot2'), isTrue);
    });
  });

  group('Wave 2 — N-11: Judul & Salinan Sheet Unlock Vault', () {
    testWidgets('Sheet unlock menampilkan Buka Kontak Tersembunyi dengan PIN sesi aktif', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith((_) => _FakePinSetAuthNotifier()),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () {
                    PrivateVaultDialogs.verifyVaultAccessWithPin(context);
                  },
                  child: const Text('Buka'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Buka'));
      await tester.pumpAndSettle();

      expect(find.text('Buka Kontak Tersembunyi'), findsOneWidget);
      expect(
        find.text('Masukkan 6 digit PIN sesi aktif untuk melanjutkan'),
        findsOneWidget,
      );
      expect(find.text('Verifikasi PIN Master'), findsNothing);
    });
  });
}
