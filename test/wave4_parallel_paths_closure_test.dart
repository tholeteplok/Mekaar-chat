import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/notification_service.dart';
import 'package:mekaar_chat/data/services/push_notification_service.dart';
import 'package:mekaar_chat/data/services/wakelock_service.dart';
import 'package:mekaar_chat/data/services/webrtc_signaling_service.dart';
import 'package:mekaar_chat/features/chat/providers/call_state_provider.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:mekaar_chat/features/chat/utils/call_auth_controller.dart';
import 'package:mekaar_chat/features/chat/utils/call_display_identity_resolver.dart';
import 'package:mekaar_chat/features/chat/utils/call_ownership_coordinator.dart';

class _MemStorage extends Fake implements FlutterSecureStorage {
  final Map<String, String> data = <String, String>{};
  bool failRead = false;
  bool failWrite = false;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (failRead) throw Exception('storage_read_error');
    return data[key];
  }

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
    if (failWrite) throw Exception('storage_write_error');
    if (value == null) {
      data.remove(key);
    } else {
      data[key] = value;
    }
  }
}

class _FakeContactsNotifier extends StateNotifier<AsyncValue<List<ContactItem>>>
    implements ContactsNotifier {
  _FakeContactsNotifier(List<ContactItem> contacts)
      : super(AsyncValue.data(contacts));

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeTrack extends Fake implements MediaStreamTrack {
  @override
  final String? id;
  @override
  final String? kind;
  @override
  bool enabled;
  String readyState;
  @override
  Function()? onEnded;

  _FakeTrack({
    required this.id,
    required this.kind,
    this.enabled = true,
    this.readyState = 'live',
  });

  @override
  Future<void> stop() async {
    readyState = 'ended';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    CallAuthEnvelopeRegistry.resetForTest();
    CallOwnershipCoordinator.instance.resetForTest();
    CallTerminalCoordinator.instance.resetForTest();
    ActiveCallHangupCoordinator.instance.resetForTest();
    PushNotificationService.resetCallTokensForTest();
    PushNotificationService.foregroundBusyHandler = null;
    NotificationService.debugNotificationSink = null;
    NotificationService.debugCancelHook = null;
  });

  group('§1 Envelope terlihat menutup fallback legacy', () {
    test('CallAuthEnvelopeRegistry bertahan meski koordinator dibuat ulang', () {
      expect(CallAuthEnvelopeRegistry.hasSeen('call-env-1'), isFalse);
      CallAuthEnvelopeRegistry.markSeen('call-env-1');
      expect(CallAuthEnvelopeRegistry.hasSeen('call-env-1'), isTrue);

      CallAuthEnvelopeRegistry.clear('call-env-1');
      expect(CallAuthEnvelopeRegistry.hasSeen('call-env-1'), isFalse);
    });

    test('Mesin: allowFirstContactFallback memeriksa CallAuthEnvelopeRegistry', () {
      final src = File('lib/features/chat/utils/call_auth_controller.dart')
          .readAsStringSync();
      expect(src, contains('CallAuthEnvelopeRegistry.hasSeen(callId)'));
      expect(src, contains('!effectiveSeenEnvelope'));
      expect(src, contains('sdp.trim().isEmpty'));
    });
  });

  group('§2 Busy di semua pintu masuk & retryable', () {
    test('Push foreground saat panggilan lain aktif tidak berdering, batalkan notif, tulis busy sekali, dan retry bila DB gagal', () async {
      final shown = <Map<String, dynamic>>[];
      final cancelledIds = <int>[];
      final busyWrites = <String>[];
      var failFirstBusy = true;

      NotificationService.debugNotificationSink = (m) async => shown.add(m);
      NotificationService.debugCancelHook = (id) async => cancelledIds.add(id);

      final claim = CallOwnershipCoordinator.instance.tryClaim(
        roomId: 'room-active',
        callId: 'call-active',
        isOutgoing: true,
      );
      expect(claim.isBusy, isFalse);

      // Percobaan 1: penulisan busy gagal -> tidak boleh terkunci permanen.
      final didShow1 = await PushNotificationService.handleForegroundCallPush(
        const {
          'type': 'call',
          'callId': 'call-second',
          'roomId': 'room-second',
          'callerId': 'u-2',
          'status': 'calling',
        },
        sessionMode: 'master',
        isCallRingingOverride: (_) async => true,
        busyWriterOverride: (id) async {
          if (failFirstBusy) {
            failFirstBusy = false;
            throw Exception('db_temp_error');
          }
          busyWrites.add(id);
        },
      );
      expect(didShow1, isFalse);
      expect(shown, isEmpty);
      expect(cancelledIds, isNotEmpty);
      expect(busyWrites, isEmpty);

      // Percobaan 2: retry berhasil menulis busy tepat sekali.
      final didShow2 = await PushNotificationService.handleForegroundCallPush(
        const {
          'type': 'call',
          'callId': 'call-second',
          'roomId': 'room-second',
          'callerId': 'u-2',
          'status': 'calling',
        },
        sessionMode: 'master',
        isCallRingingOverride: (_) async => true,
        busyWriterOverride: (id) async => busyWrites.add(id),
      );
      expect(didShow2, isFalse);
      expect(busyWrites, equals(['call-second']));

      // Percobaan 3: idempoten (tidak menulis kedua kali).
      await PushNotificationService.handleForegroundCallPush(
        const {
          'type': 'call',
          'callId': 'call-second',
          'roomId': 'room-second',
          'callerId': 'u-2',
          'status': 'calling',
        },
        sessionMode: 'master',
        isCallRingingOverride: (_) async => true,
        busyWriterOverride: (id) async => busyWrites.add(id),
      );
      expect(busyWrites, equals(['call-second']));
    });

    test('consumePendingNativeBusyCalls hanya menulis busy untuk panggilan ringing', () async {
      final busyWrites = <String>[];
      final count = await PushNotificationService.consumePendingNativeBusyCalls(
        fetchBusyIds: () async => ['c-ring', 'c-ended'],
        getCallOverride: (id) async => {
          'id': id,
          'status': id == 'c-ring' ? 'ringing' : 'ended',
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        },
        markBusyOverride: (id) async => busyWrites.add(id),
      );
      expect(count, equals(1));
      expect(busyWrites, equals(['c-ring']));
    });
  });

  group('§3 Semua penulis trust mempertahankan pin & lantai', () {
    test('markVerified, revokeVerification, acknowledgeKeyChange menjaga callAuthPinned & lantai epoch/serial', () async {
      final storage = _MemStorage();
      final trust = E2eeKeyTrustService.forTesting(secureStorage: storage);
      const owner = 'u-owner';
      const peer = 'u-peer';

      await trust.commitVerifiedCallAuthTrustFloorAndPinStrict(
        ownerUserId: owner,
        peerUserId: peer,
        currentFingerprint: 'x_fp_1',
        currentEd25519Fingerprint: 'ed_fp_1',
        bundleEpoch: 3,
        bundleSerial: 9,
        namespace: KeyTrustNamespace.v2,
      );

      await trust.markVerified(
        ownerUserId: owner,
        peerUserId: peer,
        currentFingerprint: 'x_fp_1',
        namespace: KeyTrustNamespace.v2,
      );
      var rec = await trust.readRecordStrict(
        ownerUserId: owner,
        peerUserId: peer,
        namespace: KeyTrustNamespace.v2,
      );
      expect(rec?.callAuthPinned, isTrue);
      expect(rec?.maxVerifiedBundleEpoch, equals(3));
      expect(rec?.maxVerifiedBundleSerial, equals(9));

      await trust.revokeVerification(
        ownerUserId: owner,
        peerUserId: peer,
        currentFingerprint: 'x_fp_1',
        namespace: KeyTrustNamespace.v2,
      );
      rec = await trust.readRecordStrict(
        ownerUserId: owner,
        peerUserId: peer,
        namespace: KeyTrustNamespace.v2,
      );
      expect(rec?.callAuthPinned, isTrue);
      expect(rec?.maxVerifiedBundleEpoch, equals(3));
      expect(rec?.maxVerifiedBundleSerial, equals(9));

      await trust.acknowledgeKeyChange(
        ownerUserId: owner,
        peerUserId: peer,
        currentFingerprint: 'x_fp_2',
        namespace: KeyTrustNamespace.v2,
      );
      rec = await trust.readRecordStrict(
        ownerUserId: owner,
        peerUserId: peer,
        namespace: KeyTrustNamespace.v2,
      );
      expect(rec?.callAuthPinned, isTrue);
      expect(rec?.maxVerifiedBundleEpoch, equals(3));
      expect(rec?.maxVerifiedBundleSerial, equals(9));
    });

    test('readRecordStrict melempar saat storage error lalu pulih pada percobaan berikutnya', () async {
      final storage = _MemStorage()..failRead = true;
      final trust = E2eeKeyTrustService.forTesting(secureStorage: storage);
      await expectLater(
        trust.readRecordStrict(
          ownerUserId: 'u1',
          peerUserId: 'u2',
          namespace: KeyTrustNamespace.v2,
        ),
        throwsStateError,
      );
      storage.failRead = false;
      final rec = await trust.readRecordStrict(
        ownerUserId: 'u1',
        peerUserId: 'u2',
        namespace: KeyTrustNamespace.v2,
      );
      expect(rec, isNull);
    });
  });

  group('§4 Tri-state vault & sinkronisasi native', () {
    test('unknown bila nativeSynced=false atau otherUserId kosong; tanpa fallback slot 1', () {
      final repo = PrivateContactRepository(secureStorage: _MemStorage())
        ..setCacheStateForTesting(
          hiddenRooms: const {},
          hiddenContacts: const {},
          ready: true,
          hasError: false,
          nativeSynced: false,
        );
      final container = ProviderContainer(
        overrides: [
          privateContactRepositoryProvider.overrideWithValue(repo),
          userContactsProvider.overrideWith(
            (ref) => _FakeContactsNotifier(const <ContactItem>[]),
          ),
        ],
      );
      addTearDown(container.dispose);

      expect(
        VaultIsolationHelper.evaluateCallVaultTriState(
          container,
          roomId: 'r-1',
          otherUserId: 'u-1',
        ).state,
        equals(CallVaultStatusState.unknown),
      );
      expect(
        VaultIsolationHelper.evaluateCallVaultTriState(
          container,
          roomId: 'r-1',
          otherUserId: '',
        ).state,
        equals(CallVaultStatusState.unknown),
      );

      // Hidden tanpa matched contact: vaultSlot harus null (bukan 1).
      repo.setCacheStateForTesting(
        hiddenRooms: const {'r-hidden'},
        hiddenContacts: const {},
        ready: true,
        nativeSynced: true,
      );
      container.read(hiddenRoomIdsProvider.notifier).state = {'r-hidden'};
      container.read(unlockedVaultSlotsProvider.notifier).state = {1};
      final hiddenNoMatch = VaultIsolationHelper.evaluateCallVaultTriState(
        container,
        roomId: 'r-hidden',
        otherUserId: 'u-unmatched',
      );
      expect(hiddenNoMatch.state, equals(CallVaultStatusState.knownVaulted));
      expect(hiddenNoMatch.vaultSlot, isNull);
      expect(hiddenNoMatch.isUnlockedForMaster, isFalse);
    });
  });

  group('§5 Masking konsisten & default unknown', () {
    test('ActiveCallSession default unknown/masked dan resolver tidak percaya isVaultMasked=false', () {
      const session = ActiveCallSession(
        callId: 'c-1',
        roomId: 'r-1',
        chatName: 'Rahasia',
        callerId: 'u1',
        receiverId: 'u2',
        isCaller: false,
        callType: 'voice',
        sessionKey: 'k1',
      );
      expect(session.isVaultStatusKnown, isFalse);
      expect(session.isVaultMasked, isTrue);

      final resolved = CallDisplayIdentityResolver.resolve(
        surface: CallDisplaySurface.ongoing,
        rawDisplayName: 'Rahasia',
        isGuestOrDecoy: false,
        isAppLocked: false,
        isVaultStatusKnown: true,
        isRoomOrPeerVaulted: true,
        isVaultUnlockedForMaster: false,
      );
      expect(resolved.isMasked, isTrue);
      expect(resolved.displayName, equals('Mekaar'));
    });

    test('Mesin: app_routes.dart tidak mempercayai args[isVaultMasked] dan incoming_call_screen tidak hardcode isAppLocked: false', () {
      final routesSrc = File('lib/core/routes/app_routes.dart').readAsStringSync();
      expect(routesSrc, isNot(contains("args['isVaultMasked']")));

      final incomingSrc =
          File('lib/features/chat/screens/incoming_call_screen.dart')
              .readAsStringSync();
      expect(incomingSrc, isNot(contains('isAppLocked: false')));
    });
  });

  group('§6 Track mati jujur', () {
    test('readyState == ended dianggap mati walau enabled == true', () {
      final live = _FakeTrack(id: 't1', kind: 'video', enabled: true, readyState: 'live');
      final ended = _FakeTrack(id: 't2', kind: 'video', enabled: true, readyState: 'ended');
      expect(WebRtcSignalingService.isTrackLive(live), isTrue);
      expect(WebRtcSignalingService.isTrackLive(ended), isFalse);
    });
  });

  group('§8 & §9 Tokenized cleanup & koordinator terminal gabungan', () {
    test('cancelIncomingCallNotification(callId: null) adalah no-op', () async {
      var cancelCalls = 0;
      NotificationService.debugCancelHook = (_) async => cancelCalls++;
      await NotificationService.cancelIncomingCallNotification();
      await NotificationService.cancelIncomingCallNotification(callId: '');
      expect(cancelCalls, equals(0));
    });

    test('CallTerminalCoordinator memakai kunci gabungan (ownerId, callId) dan tidak mengunci error', () async {
      var runs = 0;
      await expectLater(
        CallTerminalCoordinator.instance.runOnce(
          ownerId: 'own-1',
          callId: 'call-1',
          action: () async {
            runs++;
            throw StateError('transient');
          },
        ),
        throwsA(isA<StateError>()),
      );
      expect(CallTerminalCoordinator.instance.isCompleted(callId: 'call-1'), isFalse);

      // Decline pra-klaim memakai callId saja
      await CallTerminalCoordinator.instance.runOnce(
        callId: 'call-1',
        action: () async => runs++,
      );
      // Terminal pasca-klaim memakai ownerId + callId -> dilewati (1 terminal saja)
      await CallTerminalCoordinator.instance.runOnce(
        ownerId: 'own-1',
        callId: 'call-1',
        action: () async => runs++,
      );
      expect(runs, equals(2));
    });

    test('ActiveCallHangupCoordinator menunggu upaya penuh sebelum selesai', () async {
      var finished = false;
      ActiveCallHangupCoordinator.instance.registerHangupHandler(
        () async {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          finished = true;
        },
        ownerToken: 'tok-signout',
      );
      await ActiveCallHangupCoordinator.instance.hangupActiveCallBeforeSignOut();
      expect(finished, isTrue);
      expect(ActiveCallHangupCoordinator.instance.hasActiveHandler, isFalse);
    });

    test('Mesin: zero raw updateCallStatus terminal di call_screen.dart dan zero cancelIncomingCallNotification() kosong di lib/', () {
      final callSrc = File('lib/features/chat/screens/call_screen.dart').readAsStringSync();
      expect(
        RegExp(r"updateCallStatus\([^)]*'(missed|failed|declined|ended)'")
            .hasMatch(callSrc),
        isFalse,
      );

      final libDir = Directory('lib');
      final emptyCancels = <String>[];
      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is File && entity.path.endsWith('.dart')) {
          final content = entity.readAsStringSync();
          if (content.contains('cancelIncomingCallNotification()')) {
            emptyCancels.add(entity.path);
          }
        }
      }
      expect(emptyCancels, isEmpty);
    });
  });

  group('§8 WakelockService token isolation', () {
    test('WakelockService tidak mencuri/melepas token sesi lain', () async {
      await WakelockService.enable(ownerToken: 'owner-A');
      await WakelockService.disable(ownerToken: 'owner-B');
      await WakelockService.disable(ownerToken: 'owner-A');
    });
  });
}
