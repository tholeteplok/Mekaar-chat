import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/notification_dedup_service.dart';
import 'package:mekaar_chat/data/services/notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Wave 3 — N-13, N-14, N-15: Channel Tunggal & Kategori iOS', () {
    test('ID channel kanonis panggilan, missed call, dan SOS selaras dengan Kotlin & server', () {
      expect(NotificationService.incomingCallChannelId, 'mekaar_calls_channel_v2');
      expect(
        NotificationService.missedCallChannelId,
        'mekaar_missed_calls_channel_v2',
      );
      expect(NotificationService.sosChannelId, 'mekaar_sos_channel_v2');
      expect(NotificationService.messageChannelId, 'mekaar_message_channel_v3');
      expect(
        NotificationService.groupMessageChannelId,
        'mekaar_group_message_channel_v1',
      );
    });

    test('buildIosNotificationCategories mendaftarkan kategori trip_confirmation dan incoming_call beserta aksinya', () {
      final categories = NotificationService.buildIosNotificationCategories();
      expect(categories.length, 2);

      final tripCategory = categories.firstWhere(
        (c) => c.identifier == 'trip_confirmation',
      );
      expect(
        tripCategory.actions.map((a) => a.identifier).toList(),
        containsAll(['trip_confirm_arrived', 'trip_snooze_15']),
      );

      final callCategory = categories.firstWhere(
        (c) => c.identifier == 'incoming_call',
      );
      expect(
        callCategory.actions.map((a) => a.identifier).toList(),
        containsAll([
          NotificationService.actionCallAccept,
          NotificationService.actionCallDecline,
        ]),
      );
      final declineAction = callCategory.actions.firstWhere(
        (a) => a.identifier == NotificationService.actionCallDecline,
      );
      expect(
        declineAction.options,
        contains(DarwinNotificationActionOption.destructive),
      );
    });
  });

  group('Wave 3 — N-16: Ruang ID Panggilan & Missed Call Terpisah & Deterministik', () {
    tearDown(() {
      NotificationService.debugCancelHook = null;
      NotificationService.debugResetTrackedIds();
    });

    test('Skema ID panggilan masuk (400000..449999) dan missed call (500000..549999) deterministik dan bebas tabrakan', () {
      const sampleIds = [
        'call-uuid-1',
        'call-uuid-2',
        '9f2a31c4-0b52-41f8-a11d-908c2e0a1111',
        'short',
      ];

      for (final cid in sampleIds) {
        final incomingA = NotificationService.getIncomingCallNotificationId(cid);
        final incomingB = NotificationService.getIncomingCallNotificationId(cid);
        final missedA = NotificationService.getMissedCallNotificationId(cid);
        final missedB = NotificationService.getMissedCallNotificationId(cid);

        expect(incomingA, incomingB);
        expect(missedA, missedB);
        expect(incomingA, inInclusiveRange(400000, 449999));
        expect(missedA, inInclusiveRange(500000, 549999));
        expect(incomingA, isNot(equals(missedA)));
      }

      expect(
        NotificationService.getIncomingCallNotificationId(null),
        NotificationService.incomingCallNotificationId,
      );
    });

    test('cancelIncomingCallNotification(callId) hanya membatalkan ID deterministik dan callId null adalah no-op', () async {
      final cancelled = <int>[];
      NotificationService.debugCancelHook = (id) async {
        cancelled.add(id);
      };

      const callId = 'call-sync-cancel-1';
      final expectedId =
          NotificationService.getIncomingCallNotificationId(callId);

      await NotificationService.cancelIncomingCallNotification(callId: null);
      expect(cancelled, isEmpty);

      await NotificationService.cancelIncomingCallNotification(callId: callId);

      expect(cancelled, equals([expectedId]));
      expect(
        cancelled,
        isNot(contains(NotificationService.incomingCallNotificationId)),
      );
    });
  });

  group('Wave 3 — N-05: Sinkronisasi Penolakan Panggilan Native', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('consumeAndSyncNativeDeclinedCalls menyinkronkan semua callId tertunda dan mengantrekan yang gagal', () async {
      final synced = <String>[];
      final count = await NotificationService.consumeAndSyncNativeDeclinedCalls(
        fetchDeclinedIds: () async => ['call-ok-1', 'call-fail-2', ''],
        declineExecutor: (callId) async {
          if (callId == 'call-fail-2') {
            throw Exception('Offline');
          }
          synced.add(callId);
        },
      );

      expect(count, 1);
      expect(synced, ['call-ok-1']);

      // Pastikan call-fail-2 masuk antrean offline untuk di-replay saat koneksi pulih
      final replayed = <String>[];
      final flushed = await NotificationService.flushPendingBackgroundActions(
        callDeclineExecutor: (callId) async {
          replayed.add(callId);
        },
      );
      expect(flushed, 1);
      expect(replayed, ['call-fail-2']);
    });
  });

  group('Wave 3 — N-09: Penyatuan Ruang Kunci Dedup msg_ & call_', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('Pesan dan panggilan berbagi prefix dedup seragam lintas jalur', () {
      final nonce = DateTime.now().microsecondsSinceEpoch;
      final msgKey = 'msg_w3_$nonce';
      expect(NotificationDedupService.isDuplicate(msgKey), isFalse);
      NotificationDedupService.markNotified(msgKey);
      expect(NotificationDedupService.isDuplicate(msgKey), isTrue);

      final callKey = 'call_w3_$nonce';
      expect(NotificationDedupService.isDuplicate(callKey), isFalse);
      NotificationDedupService.markNotified(callKey);
      expect(NotificationDedupService.isDuplicate(callKey), isTrue);
    });
  });
}
