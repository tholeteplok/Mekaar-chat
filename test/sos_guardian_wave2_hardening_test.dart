import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/trip_model.dart';
import 'package:mekaar_chat/data/services/push_notification_service.dart';
import 'package:mekaar_chat/data/services/trip_monitor_service.dart';
import 'package:mekaar_chat/features/chat/providers/sos_alert_listener.dart';
import 'package:mekaar_chat/features/sos/providers/sos_provider.dart';

void main() {
  group('SG-13: Isolasi SOS pada mode Guest/Decoy (Vault)', () {
    test('shouldSuppressSosAlertForMode membungkam kontak Vault saat decoy', () {
      expect(
        shouldSuppressSosAlertForMode(
          isDecoyActive: true,
          isVaultContact: true,
        ),
        isTrue,
      );
      expect(
        shouldSuppressSosAlertForMode(
          isDecoyActive: true,
          isVaultContact: false,
        ),
        isFalse,
      );
      expect(
        shouldSuppressSosAlertForMode(
          isDecoyActive: false,
          isVaultContact: true,
        ),
        isFalse,
      );
    });

    test('PushNotificationService.shouldSuppressNotificationForSessionMode membungkam SOS Vault di mode decoy', () {
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'decoy',
          type: 'sos',
          isVaultRestricted: true,
        ),
        isTrue,
      );
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'decoy',
          type: 'sos',
          isVaultRestricted: false,
        ),
        isFalse,
      );
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'duress',
          type: 'sos',
          isVaultRestricted: false,
        ),
        isTrue,
      );
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'master',
          type: 'sos',
          isVaultRestricted: true,
        ),
        isFalse,
      );
    });
  });

  group('SG-08: State degradasi tanda tangan keamanan SOS', () {
    test('SOSState default signatureDegraded false dan copyWith dapat memperbaruinya', () {
      final base = SOSState(status: SOSStatus.active);
      expect(base.signatureDegraded, isFalse);

      final degraded = base.copyWith(signatureDegraded: true);
      expect(degraded.signatureDegraded, isTrue);

      final recovered = degraded.copyWith(signatureDegraded: false);
      expect(recovered.signatureDegraded, isFalse);
    });
  });

  group('SG-11: filterEligibleTripGuardians & delay_minutes', () {
    const guardians = [
      TripGuardianPermission(
        id: 'tg-1',
        guardianId: 'g-active-immediate',
        delayMinutes: 0,
      ),
      TripGuardianPermission(
        id: 'tg-2',
        guardianId: 'g-active-delayed-10',
        delayMinutes: 10,
      ),
      TripGuardianPermission(
        id: 'tg-3',
        guardianId: 'g-expired-or-broken',
        delayMinutes: 0,
      ),
    ];
    final activeIds = {'g-active-immediate', 'g-active-delayed-10'};

    test('menyaring guardian nonaktif/kedaluwarsa meski tanpa enforceDelay', () {
      final res = filterEligibleTripGuardians(
        tripGuardians: guardians,
        activeUnexpiredGuardianIds: activeIds,
      );
      expect(
        res.map((g) => g.guardianId).toList(),
        ['g-active-immediate', 'g-active-delayed-10'],
      );
    });

    test('menerapkan jeda delayMinutes secara bertahap saat enforceDelay = true', () {
      final at5Min = filterEligibleTripGuardians(
        tripGuardians: guardians,
        activeUnexpiredGuardianIds: activeIds,
        elapsedPastAlert: const Duration(minutes: 5),
        enforceDelay: true,
      );
      expect(at5Min.map((g) => g.guardianId).toList(), ['g-active-immediate']);

      final at10Min = filterEligibleTripGuardians(
        tripGuardians: guardians,
        activeUnexpiredGuardianIds: activeIds,
        elapsedPastAlert: const Duration(minutes: 10),
        enforceDelay: true,
      );
      expect(
        at10Min.map((g) => g.guardianId).toList(),
        ['g-active-immediate', 'g-active-delayed-10'],
      );
    });
  });

  group('Verifikasi struktural Wave 2 (SG-06, SG-07, SG-08, SG-09, SG-11, SG-13)', () {
    test('Edge Function menerapkan minimasi payload SOS & mengirim sos_ended pada UPDATE terminal', () {
      final ts = File('supabase/functions/send-push-notification/index.ts').readAsStringSync();
      expect(ts, contains('isSosUpdate'));
      expect(ts, contains('sos_ended'));
      expect(ts, contains('"auto_ended"'));
      expect(ts, isNot(contains('victimName: victimName')));
      expect(ts, contains('type: pushType'));
      expect(ts, contains('sessionId: sessionId'));
      expect(ts, contains('userId: userId'));
    });

    test('Android native pipeline mendukung minimasi lokal, sos_ended, dan decoy Vault SOS', () {
      final bridge = File('android/app/src/main/kotlin/com/mekaar/mekaar_chat/AegisNativeBridge.kt').readAsStringSync();
      final receiver = File('android/app/src/main/kotlin/com/mekaar/mekaar_chat/MekaarFirebaseMessagingReceiver.kt').readAsStringSync();
      final manager = File('android/app/src/main/kotlin/com/mekaar/mekaar_chat/MekaarSosNotificationManager.kt').readAsStringSync();
      final mainActivity = File('android/app/src/main/kotlin/com/mekaar/mekaar_chat/MainActivity.kt').readAsStringSync();

      expect(bridge, contains('"message", "sos" -> isRoomVaultLocked(context, roomId, senderId)'));
      expect(receiver, contains('AegisNativeBridge.shouldSuppressPush(context, "sos", null, userId)'));
      expect(receiver, contains('"sos_ended" ->'));
      expect(receiver, contains('MekaarSosNotificationManager.cancelSosAlert(context, sessionId)'));
      expect(manager, contains('AegisNativeBridge.resolveSenderName(context, userId)'));
      expect(mainActivity, contains('"cancelSosNotification" ->'));
    });

    test('Realtime listener & NotificationService menangani sos_ended dan isolasi decoy Vault', () {
      final realtime = File('lib/features/chat/providers/app_realtime_listener.dart').readAsStringSync();
      final listener = File('lib/features/chat/providers/sos_alert_listener.dart').readAsStringSync();
      final notif = File('lib/data/services/notification_service.dart').readAsStringSync();

      expect(realtime, contains('PostgresChangeEvent.update'));
      expect(realtime, contains('sosListener.handleUpdateSOS'));
      expect(listener, contains('void handleUpdateSOS'));
      expect(listener, contains('NotificationService.cancelLocalSOSNotification(sessionId: sessionId)'));
      expect(listener, contains('shouldSuppressSosAlertForMode('));
      expect(notif, contains('static Future<void> cancelLocalSOSNotification'));
    });

    test('SG-08 & SG-09: fallback tanda tangan dihapus dan audio-only WebRTC aktif', () {
      final sosRepo = File('lib/data/repositories/sos_repository.dart').readAsStringSync();
      final sosProvider = File('lib/features/sos/providers/sos_provider.dart').readAsStringSync();
      final activeScreen = File('lib/features/sos/screens/sos_active_screen.dart').readAsStringSync();
      final videoScreen = File('lib/features/sos/screens/video_emergency_screen.dart').readAsStringSync();
      final viewerScreen = File('lib/features/guardian/screens/sos_viewer_screen.dart').readAsStringSync();

      expect(sosRepo, isNot(contains('Fallback jika kolom sos_public_key belum ada')));
      expect(sosRepo, isNot(contains('Fallback tanpa kolom tanda tangan')));
      expect(sosProvider, isNot(contains('audio_service.dart')));
      expect(sosProvider, contains('_startAudioOnlyBroadcast'));
      expect(sosProvider, contains('pauseAudioBroadcastForVideo'));
      expect(sosProvider, contains('resumeAudioBroadcastAfterVideo'));
      expect(sosProvider, contains('signatureDegraded'));
      expect(activeScreen, contains('Tanda tangan keamanan tidak aktif'));
      expect(videoScreen, contains('pauseAudioBroadcastForVideo()'));
      expect(videoScreen, contains('resumeAudioBroadcastAfterVideo()'));
      expect(viewerScreen, contains('Audio Langsung Terhubung'));
    });

    test('SG-11: trip_provider & TripMonitorService memfilter guardian aktif dan delay_minutes', () {
      final tripProvider = File('lib/features/settings/providers/trip_provider.dart').readAsStringSync();
      final tripMonitor = File('lib/data/services/trip_monitor_service.dart').readAsStringSync();

      expect(tripProvider, contains('isGuardianRelationActiveAt('));
      expect(tripMonitor, contains('_fetchActiveUnexpiredGuardianIds'));
      expect(tripMonitor, contains('filterEligibleTripGuardians('));
      expect(tripMonitor, contains('enforceDelay: true'));
    });
  });
}
