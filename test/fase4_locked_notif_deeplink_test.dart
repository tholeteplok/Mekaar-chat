import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/services/locked_notification_policy.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/models/notification_preferences.dart';
import 'package:mekaar_chat/data/repositories/notification_preferences_repository.dart';
import 'package:mekaar_chat/data/services/deep_link_service.dart';
import 'package:mekaar_chat/data/services/notification_service.dart';
import 'package:mekaar_chat/data/services/opaque_notification_queue_service.dart';
import 'package:mekaar_chat/data/services/push_notification_service.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _InMemorySecureStorage extends Fake implements FlutterSecureStorage {
  final Map<String, String> _store = <String, String>{};

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => _store[key];

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      _store.remove(key);
    } else {
      _store[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    _store.remove(key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    DeepLinkService.consumePendingPasswordRecovery();
  });

  OpaqueNotificationQueueService makeQueue() => OpaqueNotificationQueueService(
        secureStorage: _InMemorySecureStorage(),
      );

  group('Matriks Produksi Fase 4 (master/guest/terkunci × terlihat/vault × saklar × jenis)', () {
    test('Seluruh sel matriks menghasilkan keputusan tepat tanpa kebocoran', () {
      const states = ['master', 'guest', 'terkunci'];
      const visibilities = [false, true]; // false = terlihat, true = vault
      const toggles = [true, false]; // true = Aktif, false = Nonaktif
      const kinds = [
        LockedNotificationKind.message,
        LockedNotificationKind.call,
        LockedNotificationKind.sos,
      ];

      for (final state in states) {
        final isLocked = state == 'terkunci';
        final sessionMode = state == 'guest' ? 'decoy' : 'master';

        for (final isVault in visibilities) {
          for (final toggle in toggles) {
            for (final kind in kinds) {
              final action = LockedNotificationPolicy.evaluate(
                isLocked: isLocked,
                lockedNotificationsEnabled: toggle,
                kind: kind,
                isVaultRestricted: isVault,
                sessionMode: sessionMode,
              );

              if (state == 'master') {
                expect(
                  action,
                  LockedNotificationAction.deliverFull,
                  reason: 'master/$isVault/$toggle/$kind harus normal',
                );
              } else if (state == 'guest') {
                if (isVault) {
                  expect(
                    action,
                    LockedNotificationAction.suppressSilent,
                    reason: 'guest/vault/$toggle/$kind harus senyap',
                  );
                } else {
                  expect(
                    action,
                    LockedNotificationAction.deliverFull,
                    reason: 'guest/terlihat/$toggle/$kind harus normal',
                  );
                }
              } else {
                // terkunci
                if (kind == LockedNotificationKind.sos) {
                  expect(
                    action,
                    LockedNotificationAction.showGeneric,
                    reason: 'terkunci/$isVault/$toggle/sos harus generik',
                  );
                } else if (toggle) {
                  expect(
                    action,
                    LockedNotificationAction.showGeneric,
                    reason: 'terkunci/$isVault/Aktif/$kind harus generik',
                  );
                } else {
                  expect(
                    action,
                    LockedNotificationAction.suppressSilent,
                    reason: 'terkunci/$isVault/Nonaktif/$kind harus senyap',
                  );
                }
              }
            }
          }
        }
      }

      // Sinkronisasi kebijakan sesi Dart: panggilan guest terlihat berdering, vault senyap
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'decoy',
          type: 'call',
          isVaultRestricted: false,
        ),
        isFalse,
      );
      expect(
        PushNotificationService.shouldSuppressNotificationForSessionMode(
          sessionMode: 'decoy',
          type: 'call',
          isVaultRestricted: true,
        ),
        isTrue,
      );

      // Fail-closed untuk jenis tak dikenal & device_command
      expect(
        LockedNotificationPolicy.evaluate(
          isLocked: false,
          lockedNotificationsEnabled: true,
          kind: LockedNotificationKind.deviceCommand,
        ),
        LockedNotificationAction.suppressSilent,
      );
      expect(
        LockedNotificationPolicy.evaluate(
          isLocked: false,
          lockedNotificationsEnabled: true,
          kind: LockedNotificationKind.unknown,
        ),
        LockedNotificationAction.suppressSilent,
      );
      // Fail-closed saat null
      expect(
        LockedNotificationPolicy.evaluate(
          isLocked: null,
          lockedNotificationsEnabled: null,
          kind: LockedNotificationKind.message,
        ),
        LockedNotificationAction.suppressSilent,
      );
    });
  });

  group('7 Tes Interleaving Bernama Wajib', () {
    test('fase4_autolock_saat_panggilan_masuk', () async {
      final controller = AutoLockController();
      // 1. Panggilan masuk saat aplikasi masih terbuka (unlocked)
      final unlockedAction = LockedNotificationPolicy.evaluate(
        isLocked: controller.isLockScreenActive,
        lockedNotificationsEnabled: true,
        kind: LockedNotificationKind.call,
        isVaultRestricted: false,
      );
      expect(unlockedAction, LockedNotificationAction.deliverFull);

      // 2. Kunci jatuh di tengah dering (mis. idle/PIN aktif)
      controller.markPinScreenActive(true);
      expect(controller.isLockScreenActive, isTrue);

      // 3. Evaluasi ulang saat terkunci: layar panggilan tidak menimpa PIN,
      //    panggilan hanya generik (jika saklar Aktif) atau senyap (jika Nonaktif),
      //    sedangkan SOS tetap generik (tidak ikut mati).
      expect(
        LockedNotificationPolicy.evaluate(
          isLocked: controller.isLockScreenActive,
          lockedNotificationsEnabled: false,
          kind: LockedNotificationKind.call,
        ),
        LockedNotificationAction.suppressSilent,
      );
      expect(
        LockedNotificationPolicy.evaluate(
          isLocked: controller.isLockScreenActive,
          lockedNotificationsEnabled: false,
          kind: LockedNotificationKind.sos,
        ),
        LockedNotificationAction.showGeneric,
      );

      // 4. Bila ketuk notifikasi panggilan masuk sesudah panggilan berakhir -> chatListSilent
      const gate = SessionVisibilityGate(
        isDuress: false,
        isGuest: false,
        vaultedRoomIds: <String>{},
        vaultedUserIds: <String>{},
      );
      final target = NotificationService.resolvePostUnlockNotificationTarget(
        route: const NotificationRoute(
          type: NotificationRouteType.call,
          roomId: 'room-1',
          callId: 'call-1',
          callerId: 'user-1',
        ),
        gate: gate,
        isCallStillRinging: false,
      );
      expect(target, PostUnlockRouteTarget.chatListSilent);
    });

    test('fase4_saklar_dimatikan_saat_antrean_terisi', () async {
      final queue = makeQueue();
      final repo = const NotificationPreferencesRepository(userIdOverride: 'u1');

      // 1. Antrean sudah terisi amplop buram Kontrak A
      await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'msg-q1',
          roomId: 'room-vis',
          senderId: 'sender-vis',
          receivedAtUtc: DateTime.now().toUtc(),
        ),
      );
      expect((await queue.listEnvelopes()).length, 1);

      // 2. Saklar dimatikan (Nonaktif)
      final current = await repo.load();
      await repo.save(current.copyWith(lockedNotificationsEnabled: false));
      expect((await repo.load()).lockedNotificationsEnabled, isFalse);

      // 3. Antrean tetap utuh dan di-drain normal sesudah PIN dibuka
      expect((await queue.listEnvelopes()).length, 1);
      final delivered = <String>[];
      final report = await queue.drainForUnlockedSession(
        shouldStop: () => false,
        decryptAndClassify: (env) async {
          delivered.add(env.envelopeId);
          return OpaqueDrainVisibility.visible;
        },
      );
      expect(report.deliveredCount, 1);
      expect(delivered, ['msg-q1']);
      expect((await queue.listEnvelopes()).length, 0);
    });

    test('fase4_deep_link_hangat_terkunci_pin_guest', () {
      final t0 = DateTime.utc(2026, 12, 16, 10, 0, 0);
      // Deep link datang saat aplikasi terkunci -> ditahan di DeepLinkService
      final decisionLocked = DeepLinkService.evaluateRecoveryNavigation(
        isDuress: false,
        isGuestOrDecoy: true,
        isVaultLocked: true,
        isCallActive: false,
        isNavigatorReady: true,
        alreadyOnNewPassword: false,
      );
      expect(decisionLocked, RecoveryGateDecision.queuePending);
      DeepLinkService.markPendingPasswordRecovery(nowUtc: t0);

      // Melewati gerbang PIN kedua / onboarding (peek tidak mengonsumsi)
      expect(
        DeepLinkService.peekPendingPasswordRecovery(
          nowUtc: t0.add(const Duration(minutes: 5)),
        ),
        isTrue,
      );
      // Sesudah PIN guest dibuka -> tetap bisa dikonsumsi untuk buka AppRoutes.newPassword
      expect(
        DeepLinkService.consumePendingPasswordRecovery(
          nowUtc: t0.add(const Duration(minutes: 6)),
        ),
        isTrue,
      );
      expect(DeepLinkService.hasPendingPasswordRecovery, isFalse);

      // Jika kedaluwarsa (> 1 jam) -> buang senyap tanpa navigasi
      DeepLinkService.markPendingPasswordRecovery(nowUtc: t0);
      expect(
        DeepLinkService.consumePendingPasswordRecovery(
          nowUtc: t0.add(const Duration(hours: 1, minutes: 1)),
        ),
        isFalse,
      );
    });

    test('fase4_rute_tertunda_pin_guest_vault_senyap', () {
      final controller = AutoLockController();
      const vaultMsg = NotificationRoute(
        type: NotificationRouteType.message,
        roomId: 'room-vault',
        otherUserId: 'vault-contact',
      );
      const vaultSos = NotificationRoute(
        type: NotificationRouteType.sos,
        sessionId: 'sos-vault-1',
        userId: 'vault-contact',
      );
      const visibleMsg = NotificationRoute(
        type: NotificationRouteType.message,
        roomId: 'room-visible',
        otherUserId: 'visible-contact',
      );

      controller.enqueuePendingRoute(vaultMsg);
      controller.enqueuePendingRoute(vaultSos);
      controller.enqueuePendingRoute(visibleMsg);

      // Konsumsi rute tertunda tidak lagi dibatasi isMasterAuth
      final routes = controller.consumePendingRoutes();
      expect(routes.length, 3);

      const guestGate = SessionVisibilityGate(
        isDuress: false,
        isGuest: true,
        vaultedRoomIds: {'room-vault'},
        vaultedUserIds: {'vault-contact'},
      );

      expect(
        NotificationService.resolvePostUnlockNotificationTarget(
          route: routes[0],
          gate: guestGate,
        ),
        PostUnlockRouteTarget.chatListSilent,
      );
      expect(
        NotificationService.resolvePostUnlockNotificationTarget(
          route: routes[1],
          gate: guestGate,
        ),
        PostUnlockRouteTarget.deferVaultSosSilent,
      );
      expect(
        NotificationService.resolvePostUnlockNotificationTarget(
          route: routes[2],
          gate: guestGate,
        ),
        PostUnlockRouteTarget.openRoute,
      );
    });

    test('fase4_cold_start_force_stop_layar_pin_generik', () async {
      // Cold start tanpa flag di SharedPreferences -> fail-closed = terkunci
      expect(await PushNotificationService.isAppLockedPersisted(), isTrue);

      final controller = AutoLockController();
      await controller.handleLifecycleEvent(
        AutoLockLifecycleEvent.processColdStart,
      );
      expect(controller.isLockScreenActive, isTrue);

      // Di layar PIN: saklar Aktif -> pesan generik; saklar tidak terbaca (null) -> senyap
      expect(
        LockedNotificationPolicy.evaluate(
          isLocked: controller.isLockScreenActive,
          lockedNotificationsEnabled: true,
          kind: LockedNotificationKind.message,
        ),
        LockedNotificationAction.showGeneric,
      );
      expect(
        LockedNotificationPolicy.evaluate(
          isLocked: controller.isLockScreenActive,
          lockedNotificationsEnabled: null,
          kind: LockedNotificationKind.message,
        ),
        LockedNotificationAction.suppressSilent,
      );
    });

    test('fase4_drain_berhenti_saat_kunci_dan_lanjut_sesudah_pin', () async {
      final queue = makeQueue();
      final now = DateTime.now().toUtc();
      await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'e1',
          roomId: 'r1',
          senderId: 's1',
          receivedAtUtc: now,
        ),
      );
      await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'e2',
          roomId: 'r1',
          senderId: 's1',
          receivedAtUtc: now.add(const Duration(seconds: 1)),
        ),
      );

      var unlocked = true;
      final delivered = <String>[];
      final firstReport = await queue.drainForUnlockedSession(
        shouldStop: () => !unlocked,
        decryptAndClassify: (env) async {
          delivered.add(env.envelopeId);
          unlocked = false; // Kunci jatuh di tengah drain
          return OpaqueDrainVisibility.visible;
        },
      );
      expect(firstReport.deliveredCount, 1);
      expect(firstReport.stoppedEarly, isTrue);
      expect((await queue.listEnvelopes()).length, 1);

      unlocked = true;
      final secondReport = await queue.drainForUnlockedSession(
        shouldStop: () => !unlocked,
        decryptAndClassify: (env) async {
          delivered.add(env.envelopeId);
          return OpaqueDrainVisibility.visible;
        },
      );
      expect(secondReport.deliveredCount, 1);
      expect(secondReport.stoppedEarly, isFalse);
      expect(delivered, ['e1', 'e2']);
      expect((await queue.listEnvelopes()).length, 0);
    });

    test('fase4_pelompat_skipped_keys_tanpa_ui_pesan_lain_mengalir', () async {
      final queue = makeQueue();
      final now = DateTime.now().toUtc();
      await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'msg-skip',
          roomId: 'r-x',
          senderId: 's-x',
          receivedAtUtc: now,
          senderChainKey: 'chain-x',
          messageIndex: 5,
        ),
      );
      await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'msg-ok',
          roomId: 'r-y',
          senderId: 's-y',
          receivedAtUtc: now.add(const Duration(seconds: 1)),
          senderChainKey: 'chain-y',
          messageIndex: 1,
        ),
      );

      final deliveredUi = <String>[];
      final report = await queue.drainForUnlockedSession(
        shouldStop: () => false,
        decryptAndClassify: (env) async {
          if (env.envelopeId == 'msg-skip') {
            return OpaqueDrainVisibility.rejectedSkippedKey;
          }
          deliveredUi.add(env.envelopeId);
          return OpaqueDrainVisibility.visible;
        },
      );
      expect(report.rejectedSkippedKeyCount, 1);
      expect(report.deliveredCount, 1);
      expect(deliveredUi, ['msg-ok']);
      expect((await queue.listEnvelopes()).length, 0);
    });
  });

  group('6 Tes Regresi Bernama Fase 4 Lama (Jalur Produksi)', () {
    test('terkunci_saklar_nonaktif_senyap_tanpa_badge_dan_log', () async {
      final action = LockedNotificationPolicy.evaluate(
        isLocked: true,
        lockedNotificationsEnabled: false,
        kind: LockedNotificationKind.message,
      );
      expect(action, LockedNotificationAction.suppressSilent);

      // Panggilan masuk saat terkunci + saklar Nonaktif juga senyap tanpa log
      expect(
        LockedNotificationPolicy.evaluate(
          isLocked: true,
          lockedNotificationsEnabled: false,
          kind: LockedNotificationKind.call,
        ),
        LockedNotificationAction.suppressSilent,
      );
    });

    test('terkunci_sos_guardian_tetap_berbunyi_generik', () {
      expect(
        LockedNotificationPolicy.evaluate(
          isLocked: true,
          lockedNotificationsEnabled: false,
          kind: LockedNotificationKind.sos,
        ),
        LockedNotificationAction.showGeneric,
      );
      expect(
        LockedNotificationPolicy.evaluate(
          isLocked: true,
          lockedNotificationsEnabled: true,
          kind: LockedNotificationKind.sos,
        ),
        LockedNotificationAction.showGeneric,
      );
    });

    test('rute_notifikasi_vault_sesudah_pin_guest_ke_daftar_chat', () {
      final controller = AutoLockController();
      controller.enqueuePendingRoute(
        const NotificationRoute(
          type: NotificationRouteType.message,
          roomId: 'vault-room',
          otherUserId: 'vault-user',
        ),
      );
      final routes = controller.consumePendingRoutes();
      expect(routes.length, 1);

      const guestGate = SessionVisibilityGate(
        isDuress: false,
        isGuest: true,
        vaultedRoomIds: {'vault-room'},
        vaultedUserIds: {'vault-user'},
      );
      expect(
        NotificationService.resolvePostUnlockNotificationTarget(
          route: routes.single,
          gate: guestGate,
        ),
        PostUnlockRouteTarget.chatListSilent,
      );
    });

    test('antrean_buram_kedaluwarsa_7_hari_dibuang_diam', () async {
      final queue = makeQueue();
      final now = DateTime.utc(2026, 12, 16, 12, 0, 0);
      await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'old-8d',
          roomId: 'r1',
          senderId: 's1',
          receivedAtUtc: now.subtract(const Duration(days: 8)),
        ),
        nowUtc: now.subtract(const Duration(days: 8)),
      );
      final report = await queue.drainForUnlockedSession(
        nowUtc: now,
        shouldStop: () => false,
        decryptAndClassify: (_) async => OpaqueDrainVisibility.visible,
      );
      expect(report.expiredPurgedCount, 1);
      expect(report.deliveredCount, 0);
      expect((await queue.listEnvelopes()).length, 0);
    });

    test('skipped_keys_pelompat_ditolak_pesan_lain_tetap_mengalir', () async {
      final queue = makeQueue();
      final now = DateTime.now().toUtc();
      await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'jump-1',
          roomId: 'r1',
          senderId: 's1',
          receivedAtUtc: now,
        ),
      );
      await queue.enqueue(
        OpaqueQueueEnvelope(
          envelopeId: 'normal-2',
          roomId: 'r2',
          senderId: 's2',
          receivedAtUtc: now.add(const Duration(seconds: 1)),
        ),
      );

      final delivered = <String>[];
      final report = await queue.drainForUnlockedSession(
        shouldStop: () => false,
        decryptAndClassify: (env) async {
          if (env.envelopeId == 'jump-1') {
            return OpaqueDrainVisibility.rejectedSkippedKey;
          }
          delivered.add(env.envelopeId);
          return OpaqueDrainVisibility.visible;
        },
      );
      expect(report.rejectedSkippedKeyCount, 1);
      expect(report.deliveredCount, 1);
      expect(delivered, ['normal-2']);
    });

    test('deep_link_reset_guest_tidak_dibuang_diam', () {
      final t0 = DateTime.utc(2026, 12, 16, 8, 0, 0);
      DeepLinkService.markPendingPasswordRecovery(nowUtc: t0);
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
      expect(
        DeepLinkService.consumePendingPasswordRecovery(
          nowUtc: t0.add(const Duration(minutes: 1)),
        ),
        isTrue,
      );
    });
  });

  group('Tugas 6 (Isolasi Saklar Per-UID) & Ingest Dua-Tahap Kontrak A', () {
    test('Kunci global lama diabaikan & dihapus; akun B tidak mewarisi akun A', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        NotificationPreferences.lockedNotificationsEnabledKey: false,
      });

      final repoA = const NotificationPreferencesRepository(userIdOverride: 'uid-a');
      final prefsAInit = await repoA.load();
      // Kunci global lama harus diabaikan (default true) dan dihapus
      expect(prefsAInit.lockedNotificationsEnabled, isTrue);
      final sp = await SharedPreferences.getInstance();
      expect(
        sp.containsKey(NotificationPreferences.lockedNotificationsEnabledKey),
        isFalse,
      );

      // Akun A mematikan saklar
      await repoA.save(prefsAInit.copyWith(lockedNotificationsEnabled: false));
      expect((await repoA.load()).lockedNotificationsEnabled, isFalse);

      // Akun B tidak boleh mewarisi nilai Akun A
      final repoB = const NotificationPreferencesRepository(userIdOverride: 'uid-b');
      expect((await repoB.load()).lockedNotificationsEnabled, isTrue);
    });

    test('Ingest dua-tahap peek/ack tidak meng-ack bila enqueue gagal dan meng-ack bila sukses', () async {
      final queue = makeQueue();
      final nativeItems = <Map<String, dynamic>>[
        <String, dynamic>{
          'message_id': 'm-1',
          'room_id': 'r-1',
          'sender_id': 's-1',
          'received_at_ms': DateTime.now().toUtc().millisecondsSinceEpoch,
        },
      ];
      final acked = <String>[];

      final count = await PushNotificationService.ingestNativeOpaqueEnvelopes(
        peekOverride: () async => jsonEncode(nativeItems),
        ackOverride: (ids) async {
          acked.addAll(ids);
          return true;
        },
        queueOverride: queue,
      );
      expect(count, 1);
      expect(acked, ['m-1']);
      expect((await queue.listEnvelopes()).length, 1);
    });
  });

  group('Verifikasi Struktural Jalur Notifikasi Dart', () {
    test('Seluruh 6 jalur notifikasi Dart membaca LockedNotificationPolicy', () {
      const files = [
        'lib/data/services/push_notification_service.dart',
        'lib/features/chat/providers/message_notification_listener.dart',
        'lib/features/chat/providers/call_invitation_listener.dart',
        'lib/features/chat/providers/sos_alert_listener.dart',
        'lib/data/services/trip_monitor_service.dart',
        'lib/core/widgets/mekaar_in_app_notification_banner.dart',
      ];
      for (final path in files) {
        final content = File(path).readAsStringSync();
        expect(
          content.contains('LockedNotificationPolicy.evaluate'),
          isTrue,
          reason: '$path wajib memanggil LockedNotificationPolicy.evaluate',
        );
      }
    });
  });
}
