import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/strings.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/repositories/notification_preferences_repository.dart';
import 'package:mekaar_chat/data/services/deep_link_service.dart';
import 'package:mekaar_chat/data/services/notification_service.dart';
import 'package:mekaar_chat/data/services/opaque_notification_queue_service.dart';
import 'package:mekaar_chat/data/services/push_notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('Saklar Notifikasi Terkunci & Kontrak D-17 (Tugas 1 & 3)', () {
    test('Saklar notifikasi terkunci bawaan Aktif, persisten, dan identik kedua sesi',
        () async {
      final repo = NotificationPreferencesRepository();
      final initial = await repo.load();
      expect(initial.lockedNotificationsEnabled, isTrue);
      expect(
        MekaarCopy.lockedNotificationsSubtitle,
        'Pesan dan panggilan tidak akan muncul saat aplikasi terkunci. Peringatan SOS tetap berbunyi.',
      );

      await repo.save(initial.copyWith(lockedNotificationsEnabled: false));
      final reloaded = await repo.load();
      expect(reloaded.lockedNotificationsEnabled, isFalse);
      expect(await PushNotificationService.getLockedNotificationsEnabled(),
          isFalse);
    });

    test('Kontrak D-17: terenkripsi, kunci terpisah, tanpa nama/isi/label sesi-vault',
        () async {
      final queue = OpaqueNotificationQueueService();
      final now = DateTime.parse('2026-12-16T08:00:00Z');

      final added = await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'env-1',
          receivedAtUtc: now,
          senderChainKey: 'chain-1',
          messageIndex: 1,
          ciphertextB64: base64Encode(utf8.encode('opaque-cipher-bytes')),
        ),
        nowUtc: now,
      );
      expect(added, isTrue);

      final rawBlob = await queue.readRawEncryptedBlobForTest();
      expect(rawBlob, isNotNull);
      expect(rawBlob, isNot(contains('opaque-cipher-bytes')));
      expect(rawBlob, isNot(contains('master')));
      expect(rawBlob, isNot(contains('guest')));
      expect(rawBlob, isNot(contains('vault')));

      // Dedup persisten 7 hari menolak amplop sama
      final dup = await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'env-1',
          receivedAtUtc: now.add(const Duration(hours: 2)),
          senderChainKey: 'chain-1',
          messageIndex: 1,
          ciphertextB64: base64Encode(utf8.encode('opaque-cipher-bytes')),
        ),
        nowUtc: now.add(const Duration(hours: 2)),
      );
      expect(dup, isFalse);
    });
  });

  group('6 Tes Regresi Bernama Fase 4', () {
    test('terkunci_saklar_nonaktif_senyap_tanpa_badge_dan_log', () async {
      await PushNotificationService.syncAppLocked(true);
      await PushNotificationService.syncLockedNotificationsEnabled(false);

      expect(await PushNotificationService.isAppLockedPersisted(), isTrue);
      expect(await PushNotificationService.getLockedNotificationsEnabled(),
          isFalse);

      // Verifikasi jalur native Android memeriksa isAppLocked + isLockedNotificationsEnabled
      final bridgeSrc = File(
        'android/app/src/main/kotlin/com/mekaar/mekaar_chat/AegisNativeBridge.kt',
      ).readAsStringSync();
      final fcmSrc = File(
        'android/app/src/main/kotlin/com/mekaar/mekaar_chat/MekaarFirebaseMessagingReceiver.kt',
      ).readAsStringSync();
      final callSrc = File(
        'android/app/src/main/kotlin/com/mekaar/mekaar_chat/MekaarCallNotificationManager.kt',
      ).readAsStringSync();

      expect(bridgeSrc, contains('isAppLocked(context)'));
      expect(bridgeSrc, contains('isLockedNotificationsEnabled(context)'));
      expect(bridgeSrc, contains('nm.cancelAll()'));
      expect(fcmSrc, contains('enqueueOpaquePushEnvelope'));
      expect(callSrc, contains('if (isAppLocked && !AegisNativeBridge.isLockedNotificationsEnabled(context))'));
    });

    test('terkunci_sos_guardian_tetap_berbunyi_generik', () {
      final bridgeSrc = File(
        'android/app/src/main/kotlin/com/mekaar/mekaar_chat/AegisNativeBridge.kt',
      ).readAsStringSync();
      final sosSrc = File(
        'android/app/src/main/kotlin/com/mekaar/mekaar_chat/MekaarSosNotificationManager.kt',
      ).readAsStringSync();

      // Saat isAppLocked: SOS tidak pernah ditahan (shouldSuppressPush -> false)
      expect(bridgeSrc, contains('if (type == "sos" || type == "sos_ended" || type == "device_command")'));
      // Saat isAppLocked: judul/isi SOS generik tanpa nama korban/kontak
      expect(sosSrc, contains('if (isAppLocked) {\n            "🚨 Peringatan Darurat SOS"'));
      expect(sosSrc, contains('Ada peringatan darurat SOS. Buka aplikasi untuk melihat detail.'));
    });

    test('rute_notifikasi_vault_sesudah_pin_guest_ke_daftar_chat', () {
      const guestGate = SessionVisibilityGate(
        isGuest: true,
        isDuress: false,
        vaultedUserIds: {'vault-user-1'},
        vaultedRoomIds: {'vault-room-1'},
      );
      const masterGate = SessionVisibilityGate(
        isGuest: false,
        isDuress: false,
        vaultedUserIds: {'vault-user-1'},
        vaultedRoomIds: {'vault-room-1'},
      );

      const vaultMsgRoute = NotificationRoute(
        type: NotificationRouteType.message,
        roomId: 'vault-room-1',
        otherUserId: 'vault-user-1',
      );
      const vaultCallRoute = NotificationRoute(
        type: NotificationRouteType.call,
        callId: 'call-1',
        roomId: 'vault-room-1',
        callerId: 'vault-user-1',
      );
      const publicMsgRoute = NotificationRoute(
        type: NotificationRouteType.message,
        roomId: 'public-room-1',
        otherUserId: 'public-user-1',
      );

      // Guest membuka PIN -> rute vault diarahkan ke daftar chat tanpa penjelasan
      expect(
        NotificationService.resolvePostUnlockNotificationTarget(
          route: vaultMsgRoute,
          gate: guestGate,
        ),
        PostUnlockRouteTarget.chatListSilent,
      );
      expect(
        NotificationService.resolvePostUnlockNotificationTarget(
          route: vaultCallRoute,
          gate: guestGate,
        ),
        PostUnlockRouteTarget.chatListSilent,
      );
      // Rute non-vault tetap terbuka di Guest
      expect(
        NotificationService.resolvePostUnlockNotificationTarget(
          route: publicMsgRoute,
          gate: guestGate,
        ),
        PostUnlockRouteTarget.openRoute,
      );
      // Master membuka PIN -> rute vault tetap terbuka
      expect(
        NotificationService.resolvePostUnlockNotificationTarget(
          route: vaultMsgRoute,
          gate: masterGate,
        ),
        PostUnlockRouteTarget.openRoute,
      );
    });

    test('antrean_buram_kedaluwarsa_7_hari_dibuang_diam', () async {
      final queue = OpaqueNotificationQueueService();
      final t0 = DateTime.parse('2026-12-01T00:00:00Z');

      await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'env-old',
          receivedAtUtc: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
          senderChainKey: 'chain-1',
          messageIndex: 1,
          ciphertextB64: 'Yw==',
        ),
        nowUtc: t0,
      );
      await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'env-7d',
          receivedAtUtc: t0,
          senderChainKey: 'chain-1',
          messageIndex: 1,
          ciphertextB64: 'Yw==',
        ),
        nowUtc: t0,
      );

      final tAfter8Days = t0.add(const Duration(days: 8));
      final delivered = <String>[];
      final report = await queue.drainForUnlockedSession(
        nowUtc: tAfter8Days,
        decryptAndClassify: (env) async {
          delivered.add(env.envelopeId);
          return OpaqueDrainVisibility.visible;
        },
      );

      expect(report.expiredPurgedCount, 1);
      expect(report.deliveredCount, 0);
      expect(delivered, isEmpty);
    });

    test('skipped_keys_pelompat_ditolak_pesan_lain_tetap_mengalir', () async {
      final queue = OpaqueNotificationQueueService();
      final t0 = DateTime.parse('2026-12-16T07:00:00Z');

      // 1. Pesan normal index 1
      expect(
        await queue.enqueue(
          OpaqueQueueEnvelope(
            envelopeId: 'env-1',
            receivedAtUtc: t0,
            senderChainKey: 'sender-A',
            messageIndex: 1,
            ciphertextB64: 'YTE=',
          ),
          nowUtc: t0,
        ),
        isTrue,
      );
      // 2. Pelompat index 1500 (> 1000 batas skipped keys) ditolak diam-diam
      expect(
        await queue.enqueue(
          OpaqueQueueEnvelope(
            envelopeId: 'env-jumper',
            receivedAtUtc: t0.add(const Duration(seconds: 1)),
            senderChainKey: 'sender-A',
            messageIndex: 1500,
            ciphertextB64: 'anVtcA==',
          ),
          nowUtc: t0.add(const Duration(seconds: 1)),
        ),
        isFalse,
      );
      // 3. Pesan normal berikutnya dari pengirim yang sama & pengirim lain tetap mengalir
      expect(
        await queue.enqueue(
          OpaqueQueueEnvelope(
            envelopeId: 'env-2',
            receivedAtUtc: t0.add(const Duration(seconds: 2)),
            senderChainKey: 'sender-A',
            messageIndex: 2,
            ciphertextB64: 'YTI=',
          ),
          nowUtc: t0.add(const Duration(seconds: 2)),
        ),
        isTrue,
      );
      expect(
        await queue.enqueue(
          OpaqueQueueEnvelope(
            envelopeId: 'env-other',
            receivedAtUtc: t0.add(const Duration(seconds: 3)),
            senderChainKey: 'sender-B',
            messageIndex: 0,
            ciphertextB64: 'YjA=',
          ),
          nowUtc: t0.add(const Duration(seconds: 3)),
        ),
        isTrue,
      );

      final delivered = <String>[];
      final report = await queue.drainForUnlockedSession(
        nowUtc: t0.add(const Duration(seconds: 5)),
        decryptAndClassify: (env) async {
          delivered.add(env.envelopeId);
          return OpaqueDrainVisibility.visible;
        },
      );

      expect(report.deliveredCount, 3);
      expect(delivered, ['env-1', 'env-2', 'env-other']);
      expect(delivered, isNot(contains('env-jumper')));
    });

    test('deep_link_reset_guest_tidak_dibuang_diam', () {
      // Guest saat tidak terkunci -> navigateNow (bukan rejectSilent)
      expect(
        DeepLinkService.evaluateRecoveryNavigation(
          isDuress: false,
          isGuestOrDecoy: true,
          isVaultLocked: false,
          isCallActive: false,
          isNavigatorReady: true,
          alreadyOnNewPassword: false,
        ),
        RecoveryGateDecision.navigateNow,
      );

      // Saat terkunci -> ditahan di queuePending sampai PIN dimasukkan
      expect(
        DeepLinkService.evaluateRecoveryNavigation(
          isDuress: false,
          isGuestOrDecoy: true,
          isVaultLocked: true,
          isCallActive: false,
          isNavigatorReady: true,
          alreadyOnNewPassword: false,
        ),
        RecoveryGateDecision.queuePending,
      );

      // Bila kedaluwarsa sebelum PIN dimasukkan -> dibuang diam-diam
      final t0 = DateTime.parse('2026-12-16T06:00:00Z');
      DeepLinkService.markPendingPasswordRecovery(nowUtc: t0);
      expect(
        DeepLinkService.consumePendingPasswordRecovery(
          nowUtc: t0.add(const Duration(hours: 2)),
        ),
        isFalse,
      );
    });
  });

  group('Interleaving Antrean D-17 & Matriks Konten Terlihat', () {
    test('Interleaving: dikunci ulang di tengah pengurasan & konten vault menunggu sesi Master',
        () async {
      final queue = OpaqueNotificationQueueService();
      final t0 = DateTime.parse('2026-12-16T08:00:00Z');

      await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'env-pub-1',
          receivedAtUtc: t0,
          senderChainKey: 'pub',
          messageIndex: 1,
          ciphertextB64: 'cDE=',
        ),
        nowUtc: t0,
      );
      await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'env-vault-1',
          receivedAtUtc: t0.add(const Duration(seconds: 1)),
          senderChainKey: 'vault',
          messageIndex: 1,
          ciphertextB64: 'djE=',
        ),
        nowUtc: t0.add(const Duration(seconds: 1)),
      );
      await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'env-pub-2',
          receivedAtUtc: t0.add(const Duration(seconds: 2)),
          senderChainKey: 'pub',
          messageIndex: 2,
          ciphertextB64: 'cDI=',
        ),
        nowUtc: t0.add(const Duration(seconds: 2)),
      );

      // Sesi Guest dibuka, namun terkunci ulang setelah 2 item
      var processed = 0;
      final guestDelivered = <String>[];
      final r1 = await queue.drainForUnlockedSession(
        nowUtc: t0.add(const Duration(seconds: 10)),
        shouldStop: () => processed >= 2,
        decryptAndClassify: (env) async {
          processed++;
          if (env.senderChainKey == 'vault') {
            return OpaqueDrainVisibility.deferredForOtherSession;
          }
          guestDelivered.add(env.envelopeId);
          return OpaqueDrainVisibility.visible;
        },
      );
      expect(r1.stoppedEarly, isTrue);
      expect(guestDelivered, ['env-pub-1']);
      expect(r1.deferredCount, 1);

      // Sesi Master dibuka kemudian -> env-vault-1 & env-pub-2 dikuras kronologis tanpa env-pub-1 ganda
      final masterDelivered = <String>[];
      final r2 = await queue.drainForUnlockedSession(
        nowUtc: t0.add(const Duration(seconds: 20)),
        decryptAndClassify: (env) async {
          masterDelivered.add(env.envelopeId);
          return OpaqueDrainVisibility.visible;
        },
      );
      expect(r2.stoppedEarly, isFalse);
      expect(masterDelivered, ['env-vault-1', 'env-pub-2']);
      expect(await queue.listEnvelopes(nowUtc: t0.add(const Duration(seconds: 30))),
          isEmpty);
    });
  });
}
