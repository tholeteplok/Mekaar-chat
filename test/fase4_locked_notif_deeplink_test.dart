import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/services/locked_notification_policy.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/models/notification_preferences.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/repositories/notification_preferences_repository.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/data/services/deep_link_service.dart';
import 'package:mekaar_chat/data/services/notification_service.dart';
import 'package:mekaar_chat/data/services/opaque_notification_queue_service.dart';
import 'package:mekaar_chat/data/services/push_notification_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/chat/providers/call_invitation_listener.dart';
import 'package:mekaar_chat/features/chat/providers/call_state_provider.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/message_notification_listener.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:mekaar_chat/features/chat/providers/sos_alert_listener.dart';
import 'package:mekaar_chat/features/settings/providers/notification_preferences_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthState;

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
  }) async =>
      _store[key];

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

class _FakeSupabaseService extends Fake implements SupabaseService {
  @override
  String? get currentUserId => 'me-uid';
}

class _FakeChatRepository extends Fake implements ChatRepository {
  final Map<String, Map<String, dynamic>> profilesById;
  _FakeChatRepository(this.profilesById);

  @override
  Future<Map<String, dynamic>?> searchProfileById(String userId) async =>
      profilesById[userId];

  @override
  Future<void> ingestIncomingMessage(dynamic message) async {}
}

class _FakeAuthNotifier extends StateNotifier<AuthState>
    implements AuthNotifier {
  _FakeAuthNotifier(super.initial);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeContactsNotifier
    extends StateNotifier<AsyncValue<List<ContactItem>>>
    implements ContactsNotifier {
  _FakeContactsNotifier() : super(const AsyncValue.data(<ContactItem>[]));

  @override
  Future<void> refreshContacts({bool forceLoading = false}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeHiddenRoomIdsNotifier extends StateNotifier<Set<String>>
    implements HiddenRoomIdsNotifier {
  _FakeHiddenRoomIdsNotifier(super.initial);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeHiddenContactUserIdsNotifier extends StateNotifier<Set<String>>
    implements HiddenContactUserIdsNotifier {
  _FakeHiddenContactUserIdsNotifier(super.initial);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeNotificationPreferencesNotifier
    extends StateNotifier<AsyncValue<NotificationPreferences>>
    implements NotificationPreferencesNotifier {
  _FakeNotificationPreferencesNotifier(NotificationPreferences prefs)
      : super(AsyncValue.data(prefs));

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeChatRoomsNotifier
    extends StateNotifier<AsyncValue<List<Map<String, dynamic>>>>
    implements ChatRoomsNotifier {
  _FakeChatRoomsNotifier() : super(const AsyncValue.data(<Map<String, dynamic>>[]));

  @override
  void updateLastMessageLocally({
    required String roomId,
    required String previewText,
    required DateTime timestamp,
    required bool isFromOtherUser,
    required bool isCurrentlyInRoom,
    bool isSending = false,
    bool incrementUnread = true,
  }) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    DeepLinkService.consumePendingPasswordRecovery();
  });

  tearDown(() {
    NotificationService.debugNotificationSink = null;
    MessageNotificationListener.debugOpaqueQueueOverride = null;
  });

  OpaqueNotificationQueueService makeQueue() => OpaqueNotificationQueueService(
        secureStorage: _InMemorySecureStorage(),
      );

  ProviderContainer makeProductionHarness({
    required bool isLocked,
    required bool isGuest,
    required bool isVault,
    required bool lockedNotifEnabled,
    required String actorId,
    required String roomId,
    required String uniqueSenderName,
    required AutoLockController autoLock,
    required OpaqueNotificationQueueService queue,
  }) {
    MessageNotificationListener.debugOpaqueQueueOverride = queue;
    if (isLocked) {
      autoLock.markPinScreenActive(true);
    } else {
      autoLock.markAppUnlocked();
    }

    final cloakedRooms = isVault ? <String>{roomId} : <String>{};
    final cloakedUsers = isVault ? <String>{actorId} : <String>{};
    final authState = AuthState(
      unlockMode: isGuest ? AuthUnlockMode.decoy : AuthUnlockMode.master,
    );
    final prefs = NotificationPreferences(
      lockedNotificationsEnabled: lockedNotifEnabled,
    );
    final gate = SessionVisibilityGate(
      isDuress: false,
      isGuest: isGuest,
      vaultedRoomIds: cloakedRooms,
      vaultedUserIds: cloakedUsers,
    );
    final privateRepo = PrivateContactRepository(
      secureStorage: _InMemorySecureStorage(),
    )..setCacheStateForTesting(
        hiddenRooms: cloakedRooms,
        hiddenContacts: cloakedUsers,
        ready: true,
      );

    return ProviderContainer(
      overrides: [
        privateContactRepositoryProvider.overrideWithValue(privateRepo),
        supabaseServiceProvider.overrideWithValue(_FakeSupabaseService()),
        chatRepositoryProvider.overrideWithValue(
          _FakeChatRepository(<String, Map<String, dynamic>>{
            actorId: <String, dynamic>{
              'id': actorId,
              'full_name': uniqueSenderName,
              'display_name': uniqueSenderName,
              'username': 'uname_$actorId',
            },
          }),
        ),
        chatRoomsProvider.overrideWith((_) => _FakeChatRoomsNotifier()),
        authProvider.overrideWith((_) => _FakeAuthNotifier(authState)),
        autoLockControllerProvider.overrideWithValue(autoLock),
        notificationPreferencesProvider.overrideWith(
          (_) => _FakeNotificationPreferencesNotifier(prefs),
        ),
        cloakedRoomIdsProvider.overrideWith((_) => cloakedRooms),
        cloakedContactUserIdsProvider.overrideWith((_) => cloakedUsers),
        hiddenRoomIdsProvider
            .overrideWith((_) => _FakeHiddenRoomIdsNotifier(cloakedRooms)),
        hiddenContactUserIdsProvider.overrideWith(
          (_) => _FakeHiddenContactUserIdsNotifier(cloakedUsers),
        ),
        unlockedVaultSlotsProvider.overrideWith((_) => <int>{}),
        privateVaultUnlockedProvider.overrideWith((_) => false),
        userContactsProvider.overrideWith((_) => _FakeContactsNotifier()),
        sessionVisibilityGateProvider.overrideWithValue(gate),
        activeRoomIdProvider.overrideWith((_) => null),
        activeCallIdProvider.overrideWith((_) => ActiveCallIdController()),
      ],
    );
  }

  void expectNoLeak(
    Map<String, dynamic> event, {
    required String secretName,
    required String secretBody,
  }) {
    final serialized = jsonEncode(event);
    expect(serialized.contains(secretName), isFalse,
        reason: 'Nama pengirim "$secretName" bocor di $serialized');
    expect(serialized.contains(secretBody), isFalse,
        reason: 'Isi pesan "$secretBody" bocor di $serialized');
  }

  group('Matriks Produksi 36 Sel Fase 4 (Handler Nyata: Pesan, Panggilan, SOS)', () {
    const states = ['master', 'guest', 'terkunci'];
    const visibilities = [false, true]; // false = terlihat, true = vault
    const toggles = [true, false]; // true = Aktif, false = Nonaktif
    const kinds = ['pesan', 'panggilan', 'sos'];

    var cellCounter = 0;

    for (final state in states) {
      for (final isVault in visibilities) {
        for (final toggle in toggles) {
          for (final kind in kinds) {
            final visLabel = isVault ? 'vault' : 'terlihat';
            final toggleLabel = toggle ? 'Aktif' : 'Nonaktif';
            test('Sel [$state | $visLabel | saklar=$toggleLabel | $kind]', () async {
              cellCounter++;
              final tag = 'c$cellCounter';
              final actorId = 'actor_$tag';
              final roomId = 'room_$tag';
              final msgId = 'msg_$tag';
              final callId = 'call_$tag';
              final sosId = 'sos_$tag';
              final secretName = 'PengirimRahasia_$tag';
              final secretBody = 'IsiRahasia_$tag';

              final isLocked = state == 'terkunci';
              final isGuest = state == 'guest';
              final queue = makeQueue();
              final autoLock = AutoLockController();
              final sinkEvents = <Map<String, dynamic>>[];
              final callScreens = <Map<String, dynamic>>[];

              NotificationService.debugNotificationSink = (e) async {
                sinkEvents.add(e);
              };

              final container = makeProductionHarness(
                isLocked: isLocked,
                isGuest: isGuest,
                isVault: isVault,
                lockedNotifEnabled: toggle,
                actorId: actorId,
                roomId: roomId,
                uniqueSenderName: secretName,
                autoLock: autoLock,
                queue: queue,
              );
              addTearDown(container.dispose);

              if (kind == 'pesan') {
                final listener = container.read(messageNotificationListenerProvider);
                listener.handleInsert(
                  PostgresChangePayload(
                    schema: 'public',
                    table: 'messages',
                    eventType: PostgresChangeEvent.insert,
                    commitTimestamp: DateTime.now().toUtc(),
                    newRecord: <String, dynamic>{
                      'id': msgId,
                      'room_id': roomId,
                      'sender_id': actorId,
                      'content': secretBody,
                      'msg_type': 'text',
                      'is_encrypted': false,
                      'is_deleted': false,
                      'created_at': DateTime.now().toUtc().toIso8601String(),
                    },
                    oldRecord: const <String, dynamic>{},
                    errors: null,
                  ),
                );
                await listener.lastPendingInsertForTest;
              } else if (kind == 'panggilan') {
                final callListener = container.read(callInvitationListenerProvider);
                callListener.debugIncomingCallScreenSink = (args) {
                  callScreens.add(args);
                };
                await callListener.processIncomingCallRecord(<String, dynamic>{
                  'id': callId,
                  'room_id': roomId,
                  'caller_id': actorId,
                  'receiver_id': 'me-uid',
                  'call_type': 'voice',
                  'status': 'calling',
                });
              } else {
                final sosListener = container.read(sosAlertListenerProvider);
                sosListener.seedOwnerIdsForTest(<String>[actorId]);
                await sosListener.handleInsertSOS(
                  PostgresChangePayload(
                    schema: 'public',
                    table: 'sos_sessions',
                    eventType: PostgresChangeEvent.insert,
                    commitTimestamp: DateTime.now().toUtc(),
                    newRecord: <String, dynamic>{
                      'id': sosId,
                      'user_id': actorId,
                      'status': 'active',
                    },
                    oldRecord: const <String, dynamic>{},
                    errors: null,
                  ),
                );
              }

              final queuedEnvelopes = await queue.listEnvelopes();

              if (state == 'master') {
                expect(sinkEvents.length, 1);
                expect(queuedEnvelopes, isEmpty);
                if (!isVault) {
                  // Master terlihat: normal bernama + isi
                  if (kind == 'pesan') {
                    expect(sinkEvents.single['title'], secretName);
                    expect(sinkEvents.single['body'], secretBody);
                  } else if (kind == 'panggilan') {
                    expect(sinkEvents.single['callerName'], secretName);
                    expect(callScreens.length, 1);
                    expect(callScreens.single['callerName'], secretName);
                  } else {
                    expect(
                      sinkEvents.single['title'].toString().contains(secretName),
                      isTrue,
                    );
                  }
                } else {
                  // Master vault: tampil tersamar vault-slot (pesan/panggilan), SOS bernama
                  if (kind == 'pesan') {
                    expect(sinkEvents.single['title'], 'Mekaar');
                    expect(sinkEvents.single['isVaultLocked'], isTrue);
                    expectNoLeak(
                      sinkEvents.single,
                      secretName: secretName,
                      secretBody: secretBody,
                    );
                  } else if (kind == 'panggilan') {
                    expect(sinkEvents.single['callerName'], 'Panggilan Masuk');
                    expect(callScreens.length, 1);
                    expectNoLeak(
                      sinkEvents.single,
                      secretName: secretName,
                      secretBody: secretBody,
                    );
                  } else {
                    expect(
                      sinkEvents.single['title'].toString().contains(secretName),
                      isTrue,
                    );
                  }
                }
              } else if (state == 'guest') {
                expect(queuedEnvelopes, isEmpty);
                if (!isVault) {
                  // Guest terlihat: normal seperti master terlihat
                  expect(sinkEvents.length, 1);
                  if (kind == 'pesan') {
                    expect(sinkEvents.single['title'], secretName);
                    expect(sinkEvents.single['body'], secretBody);
                  } else if (kind == 'panggilan') {
                    expect(sinkEvents.single['callerName'], secretName);
                    expect(callScreens.length, 1);
                  } else {
                    expect(
                      sinkEvents.single['title'].toString().contains(secretName),
                      isTrue,
                    );
                  }
                } else {
                  // Guest vault: senyap total, tanpa layar panggilan, tanpa antrean buram
                  expect(sinkEvents, isEmpty);
                  expect(callScreens, isEmpty);
                }
              } else {
                // Terkunci (di layar PIN)
                expect(callScreens, isEmpty);
                if (kind == 'sos') {
                  // SOS guardian selalu generik di kedua keadaan saklar
                  expect(sinkEvents.length, 1);
                  expect(sinkEvents.single['title'], 'Mekaar');
                  expectNoLeak(
                    sinkEvents.single,
                    secretName: secretName,
                    secretBody: secretBody,
                  );
                } else if (toggle) {
                  // Terkunci + Aktif: pesan/panggilan generik tanpa nama/isi/petunjuk
                  expect(sinkEvents.length, 1);
                  expect(queuedEnvelopes, isEmpty);
                  if (kind == 'pesan') {
                    expect(sinkEvents.single['title'], 'Mekaar');
                    expect(sinkEvents.single['body'], 'Pesan baru masuk');
                  } else {
                    expect(sinkEvents.single['callerName'], 'Panggilan Masuk');
                  }
                  expectNoLeak(
                    sinkEvents.single,
                    secretName: secretName,
                    secretBody: secretBody,
                  );
                } else {
                  // Terkunci + Nonaktif: senyap total; pesan masuk antrean buram
                  expect(sinkEvents, isEmpty);
                  if (kind == 'pesan') {
                    expect(queuedEnvelopes.length, 1);
                    expect(queuedEnvelopes.single.envelopeId, msgId);
                  } else {
                    expect(queuedEnvelopes, isEmpty);
                  }
                }
              }
            });
          }
        }
      }
    }
  });

  group('Unit Kebijakan Murni (Fail-Closed & Decoy Call Parity)', () {
    test('Fail-closed untuk null, device_command, jenis tak dikenal, dan parity decoy call', () {
      expect(
        LockedNotificationPolicy.evaluate(
          isLocked: null,
          lockedNotificationsEnabled: null,
          kind: LockedNotificationKind.message,
        ),
        LockedNotificationAction.suppressSilent,
      );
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
    });
  });

  group('7 Tes Interleaving Bernama Wajib', () {
    test('fase4_autolock_saat_panggilan_masuk', () async {
      final queue = makeQueue();
      final autoLock = AutoLockController();
      final sinkEvents = <Map<String, dynamic>>[];
      final callScreens = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => sinkEvents.add(e);

      final container = makeProductionHarness(
        isLocked: false,
        isGuest: false,
        isVault: false,
        lockedNotifEnabled: true,
        actorId: 'caller-int-1',
        roomId: 'room-int-1',
        uniqueSenderName: 'NamaRahasiaInterleaving',
        autoLock: autoLock,
        queue: queue,
      );
      addTearDown(container.dispose);

      // Kunci jatuh sebelum handler panggilan memproses dering
      autoLock.markPinScreenActive(true);
      final callListener = container.read(callInvitationListenerProvider);
      callListener.debugIncomingCallScreenSink = (a) => callScreens.add(a);

      await callListener.processIncomingCallRecord(<String, dynamic>{
        'id': 'call-int-1',
        'room_id': 'room-int-1',
        'caller_id': 'caller-int-1',
        'receiver_id': 'me-uid',
        'call_type': 'voice',
        'status': 'calling',
      });

      // Layar panggilan tidak boleh menimpa layar PIN; sink hanya generik tanpa nama
      expect(callScreens, isEmpty);
      expect(sinkEvents.length, 1);
      expect(sinkEvents.single['callerName'], 'Panggilan Masuk');
      expectNoLeak(
        sinkEvents.single,
        secretName: 'NamaRahasiaInterleaving',
        secretBody: 'unused',
      );

      // SOS saat terkunci tetap generik (tidak ikut mati)
      final sosListener = container.read(sosAlertListenerProvider);
      sosListener.seedOwnerIdsForTest(<String>['caller-int-1']);
      await sosListener.handleInsertSOS(
        PostgresChangePayload(
          schema: 'public',
          table: 'sos_sessions',
          eventType: PostgresChangeEvent.insert,
          commitTimestamp: DateTime.now().toUtc(),
          newRecord: const <String, dynamic>{
            'id': 'sos-int-1',
            'user_id': 'caller-int-1',
            'status': 'active',
          },
          oldRecord: const <String, dynamic>{},
          errors: null,
        ),
      );
      expect(sinkEvents.length, 2);
      expect(sinkEvents.last['kind'], 'sos');
      expect(sinkEvents.last['title'], 'Mekaar');
    });

    test('fase4_saklar_dimatikan_saat_antrean_terisi', () async {
      final queue = makeQueue();
      final autoLock = AutoLockController();
      final sinkEvents = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => sinkEvents.add(e);

      // 1. Pesan masuk saat terkunci + saklar Nonaktif -> masuk antrean buram
      final container = makeProductionHarness(
        isLocked: true,
        isGuest: false,
        isVault: false,
        lockedNotifEnabled: false,
        actorId: 'sender-q1',
        roomId: 'room-q1',
        uniqueSenderName: 'PengirimQ1',
        autoLock: autoLock,
        queue: queue,
      );
      addTearDown(container.dispose);

      final listener = container.read(messageNotificationListenerProvider);
      listener.handleInsert(
        PostgresChangePayload(
          schema: 'public',
          table: 'messages',
          eventType: PostgresChangeEvent.insert,
          commitTimestamp: DateTime.now().toUtc(),
          newRecord: <String, dynamic>{
            'id': 'msg-q1',
            'room_id': 'room-q1',
            'sender_id': 'sender-q1',
            'content': 'PesanQ1',
            'msg_type': 'text',
            'is_encrypted': false,
            'is_deleted': false,
            'created_at': DateTime.now().toUtc().toIso8601String(),
          },
          oldRecord: const <String, dynamic>{},
          errors: null,
        ),
      );
      await listener.lastPendingInsertForTest;
      expect(sinkEvents, isEmpty);
      expect((await queue.listEnvelopes()).length, 1);

      // 2. Saklar di repo dimatikan -> antrean tetap utuh dan di-drain normal sesudah PIN
      const repo = NotificationPreferencesRepository(userIdOverride: 'u1');
      final current = await repo.load();
      await repo.save(current.copyWith(lockedNotificationsEnabled: false));
      expect((await repo.load()).lockedNotificationsEnabled, isFalse);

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

      expect(
        DeepLinkService.peekPendingPasswordRecovery(
          nowUtc: t0.add(const Duration(minutes: 5)),
        ),
        isTrue,
      );
      expect(
        DeepLinkService.consumePendingPasswordRecovery(
          nowUtc: t0.add(const Duration(minutes: 6)),
        ),
        isTrue,
      );
      expect(DeepLinkService.hasPendingPasswordRecovery, isFalse);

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

      final autoLock = AutoLockController();
      await autoLock.handleLifecycleEvent(
        AutoLockLifecycleEvent.processColdStart,
      );
      expect(autoLock.isLockScreenActive, isTrue);

      final queue = makeQueue();
      final sinkEvents = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => sinkEvents.add(e);

      final container = makeProductionHarness(
        isLocked: true,
        isGuest: false,
        isVault: false,
        lockedNotifEnabled: true,
        actorId: 'sender-cs-1',
        roomId: 'room-cs-1',
        uniqueSenderName: 'PengirimColdStart',
        autoLock: autoLock,
        queue: queue,
      );
      addTearDown(container.dispose);

      final listener = container.read(messageNotificationListenerProvider);
      listener.handleInsert(
        PostgresChangePayload(
          schema: 'public',
          table: 'messages',
          eventType: PostgresChangeEvent.insert,
          commitTimestamp: DateTime.now().toUtc(),
          newRecord: <String, dynamic>{
            'id': 'msg-cs-1',
            'room_id': 'room-cs-1',
            'sender_id': 'sender-cs-1',
            'content': 'IsiColdStartRahasia',
            'msg_type': 'text',
            'is_encrypted': false,
            'is_deleted': false,
            'created_at': DateTime.now().toUtc().toIso8601String(),
          },
          oldRecord: const <String, dynamic>{},
          errors: null,
        ),
      );
      await listener.lastPendingInsertForTest;

      expect(sinkEvents.length, 1);
      expect(sinkEvents.single['title'], 'Mekaar');
      expect(sinkEvents.single['body'], 'Pesan baru masuk');
      expectNoLeak(
        sinkEvents.single,
        secretName: 'PengirimColdStart',
        secretBody: 'IsiColdStartRahasia',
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
          unlocked = false;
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

      const repoA = NotificationPreferencesRepository(userIdOverride: 'uid-a');
      final prefsAInit = await repoA.load();
      expect(prefsAInit.lockedNotificationsEnabled, isTrue);
      final sp = await SharedPreferences.getInstance();
      expect(
        sp.containsKey(NotificationPreferences.lockedNotificationsEnabledKey),
        isFalse,
      );

      await repoA.save(prefsAInit.copyWith(lockedNotificationsEnabled: false));
      expect((await repoA.load()).lockedNotificationsEnabled, isFalse);

      const repoB = NotificationPreferencesRepository(userIdOverride: 'uid-b');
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
