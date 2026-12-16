import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/navigation/app_navigator.dart';
import 'package:mekaar_chat/core/widgets/mekaar_in_app_notification_banner.dart';
import 'package:mekaar_chat/data/services/notification_service.dart';
import 'package:mekaar_chat/data/services/push_notification_service.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    NotificationService.overrideNotificationsEnabled = null;
    MekaarInAppNotificationBanner.dismiss();
    await PushNotificationService.syncAppLocked(false);
  });

  tearDown(() async {
    NotificationService.overrideNotificationsEnabled = null;
    MekaarInAppNotificationBanner.dismiss();
    await PushNotificationService.syncAppLocked(true);
  });

  Widget buildTestHarness() {
    return MaterialApp(
      navigatorKey: AppNavigator.navigatorKey,
      home: const Scaffold(body: Center(child: Text('Home'))),
    );
  }

  group('Paket 1 NU-01 — Bisu Per-Ruang (is_muted & muted_until)', () {
    test('buildMutedRoomsMap memetakan permanen, berjangka aktif, dan melewati kedaluwarsa/non-bisu', () {
      final nowUtc = DateTime.utc(2026, 12, 9, 8, 0, 0);
      final futureUtc = DateTime.utc(2026, 12, 9, 10, 0, 0);
      final pastUtc = DateTime.utc(2026, 12, 9, 7, 30, 0);

      final rooms = <Map<String, dynamic>>[
        {
          'id': 'room-perm',
          'isMuted': true,
          'mutedUntil': null,
        },
        {
          'id': 'room-timed-iso',
          'isMuted': true,
          'mutedUntil': futureUtc.toIso8601String(),
        },
        {
          'id': 'room-timed-dt',
          'isMuted': true,
          'mutedUntil': DateTime.utc(2026, 12, 9, 12, 0, 0),
        },
        {
          'id': 'room-expired',
          'isMuted': true,
          'mutedUntil': pastUtc.toIso8601String(),
        },
        {
          'id': 'room-active',
          'isMuted': false,
          'mutedUntil': futureUtc.toIso8601String(),
        },
        {
          // Ruang Vault yang dibisukan harus tetap ikut karena hanya membawa UUID + epoch ms
          'id': 'room-vault-muted',
          'isMuted': true,
          'mutedUntil': null,
        },
      ];

      final map = buildMutedRoomsMap(rooms: rooms, now: nowUtc);

      expect(map['room-perm'], 0);
      expect(map['room-timed-iso'], futureUtc.millisecondsSinceEpoch);
      expect(
        map['room-timed-dt'],
        DateTime.utc(2026, 12, 9, 12, 0, 0).millisecondsSinceEpoch,
      );
      expect(map['room-vault-muted'], 0);
      expect(map.containsKey('room-expired'), isFalse);
      expect(map.containsKey('room-active'), isFalse);
    });

    test('PushNotificationService.isRoomMuted menghormati permanen, belum kedaluwarsa, dan kedaluwarsa', () async {
      final futureUtc = DateTime.utc(2026, 12, 9, 10, 0, 0);
      final pastUtc = DateTime.utc(2026, 12, 9, 6, 0, 0);
      final checkNow = DateTime.utc(2026, 12, 9, 8, 0, 0);

      await PushNotificationService.syncNotificationNameMap(
        roomNames: const {},
        roomIsGroup: const {},
        senderNames: const {},
        mutedRooms: {
          'r-perm': 0,
          'r-active': futureUtc.millisecondsSinceEpoch,
          'r-expired': pastUtc.millisecondsSinceEpoch,
        },
      );

      expect(
        await PushNotificationService.isRoomMuted('r-perm', now: checkNow),
        isTrue,
      );
      expect(
        await PushNotificationService.isRoomMuted('r-active', now: checkNow),
        isTrue,
      );
      expect(
        await PushNotificationService.isRoomMuted('r-expired', now: checkNow),
        isFalse,
      );
      expect(
        await PushNotificationService.isRoomMuted('r-unknown', now: checkNow),
        isFalse,
      );
    });

    test('PushNotificationService.updateSingleRoomMuteCache menyalakan & mematikan bisu seketika', () async {
      final checkNow = DateTime.utc(2026, 12, 9, 8, 0, 0);
      await PushNotificationService.updateSingleRoomMuteCache(
        roomId: 'r-toggle',
        isMuted: true,
      );
      expect(
        await PushNotificationService.isRoomMuted('r-toggle', now: checkNow),
        isTrue,
      );

      final futureUtc = DateTime.utc(2026, 12, 9, 9, 0, 0);
      await PushNotificationService.updateSingleRoomMuteCache(
        roomId: 'r-toggle',
        isMuted: true,
        mutedUntil: futureUtc,
      );
      expect(
        await PushNotificationService.isRoomMuted('r-toggle', now: checkNow),
        isTrue,
      );
      expect(
        await PushNotificationService.isRoomMuted(
          'r-toggle',
          now: DateTime.utc(2026, 12, 9, 9, 5, 0),
        ),
        isFalse,
      );

      await PushNotificationService.updateSingleRoomMuteCache(
        roomId: 'r-toggle',
        isMuted: false,
      );
      expect(
        await PushNotificationService.isRoomMuted('r-toggle', now: checkNow),
        isFalse,
      );
    });
  });

  group('Paket 1 NU-11 & NU-12 — Kebijakan Banner Foreground', () {
    testWidgets(
      'Saat notifikasi OS aktif & app di foreground: pesan tampil di MekaarInAppNotificationBanner (termasuk avatarUrl 1:1)',
      (tester) async {
        NotificationService.overrideNotificationsEnabled = true;

        await tester.pumpWidget(buildTestHarness());
        await tester.pumpAndSettle();

        expect(
          NotificationService.shouldUseInAppBanner(allowInAppBanner: true),
          isTrue,
        );
        expect(
          NotificationService.shouldUseInAppBanner(allowInAppBanner: false),
          isFalse,
        );

        await NotificationService.showMessageNotification(
          title: 'Budi',
          body: 'Halo, sudah sampai?',
          roomId: 'room-budi',
          route: const NotificationRoute(
            type: NotificationRouteType.message,
            roomId: 'room-budi',
            chatName: 'Budi',
            chatAvatar: 'B',
            chatAvatarUrl: 'https://example.com/budi.jpg',
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        final bannerFinder = find.byType(MekaarInAppNotificationBanner);
        expect(bannerFinder, findsOneWidget);
        final bannerWidget = tester.widget<MekaarInAppNotificationBanner>(
          bannerFinder,
        );
        expect(bannerWidget.title, 'Budi');
        expect(bannerWidget.body, 'Halo, sudah sampai?');
        expect(
          bannerWidget.avatarUrl,
          'https://example.com/budi.jpg',
        );

        MekaarInAppNotificationBanner.dismiss();
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'Saat notifikasi OS aktif & app di foreground: panggilan tak terjawab tampil di MekaarInAppNotificationBanner',
      (tester) async {
        NotificationService.overrideNotificationsEnabled = true;

        await tester.pumpWidget(buildTestHarness());
        await tester.pumpAndSettle();

        await NotificationService.showMissedCallNotification(
          callerName: 'Mika',
          callType: 'video',
          roomId: 'room-mika',
          callId: 'call-123',
          callerId: 'u-mika',
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(find.byType(MekaarInAppNotificationBanner), findsOneWidget);
        expect(find.text('Panggilan video tak terjawab'), findsOneWidget);
        expect(
          find.text('Mika (Panggilan video)'),
          findsOneWidget,
        );

        MekaarInAppNotificationBanner.dismiss();
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'Vault terkunci menjaga judul/isi netral tanpa avatar di banner foreground',
      (tester) async {
        NotificationService.overrideNotificationsEnabled = true;

        await tester.pumpWidget(buildTestHarness());
        await tester.pumpAndSettle();

        await NotificationService.showMessageNotification(
          title: 'Mekaar',
          body: 'Pesan baru masuk',
          roomId: 'room-vault',
          isVaultLocked: true,
          route: const NotificationRoute(
            type: NotificationRouteType.message,
            roomId: 'room-vault',
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        final bannerFinder = find.byType(MekaarInAppNotificationBanner);
        expect(bannerFinder, findsOneWidget);
        final bannerWidget = tester.widget<MekaarInAppNotificationBanner>(
          bannerFinder,
        );
        expect(bannerWidget.title, 'Mekaar');
        expect(bannerWidget.body, 'Pesan baru masuk');
        expect(bannerWidget.avatarUrl, isNull);

        MekaarInAppNotificationBanner.dismiss();
        await tester.pumpAndSettle();
      },
    );
  });
}
