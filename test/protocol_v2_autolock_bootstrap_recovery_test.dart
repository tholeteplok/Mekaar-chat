import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestBridge implements ProtocolV2NativeBridge {
  int initCalls = 0;
  int activeInits = 0;
  int maxConcurrentInits = 0;
  int closeCalls = 0;
  int markPublishedCalls = 0;
  BigInt _nextHandle = BigInt.one;
  final List<String> events = [];

  Future<void> Function(String userId)? onInit;
  bool Function()? shouldFailNeedsFallback;

  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async {
    initCalls++;
    activeInits++;
    if (activeInits > maxConcurrentInits) {
      maxConcurrentInits = activeInits;
    }
    events.add('init_start:$userId');
    try {
      if (onInit != null) {
        await onInit!(userId);
      }
      final h = _nextHandle;
      _nextHandle += BigInt.one;
      events.add('init_done:$userId:$h');
      return h;
    } finally {
      activeInits--;
    }
  }

  @override
  Future<void> closeEngine({
    required BigInt handleId,
    required BigInt? masterKeySlotId,
  }) async {
    closeCalls++;
    events.add('close:$handleId');
  }

  @override
  Future<String> exportSignedBundleJson({
    required BigInt handleId,
    required String deviceId,
    required int deviceEpoch,
  }) async =>
      jsonEncode({
        'serial': 1,
        'device_epoch': deviceEpoch,
        'identity': {
          'x25519': List<int>.filled(32, 1),
          'ed25519': List<int>.filled(32, 2),
        },
        'pq_pk': List<int>.filled(1184, 3),
        'signature': List<int>.filled(64, 4),
      });

  @override
  Future<String> refillPrekeysJson({
    required BigInt handleId,
    required String deviceId,
    required int targetCount,
  }) async =>
      jsonEncode({
        'olm_one_time_keys': [
          {
            'key_id': 'otk-1',
            'public_key': List<int>.filled(32, 5),
            'signature': List<int>.filled(64, 6),
          },
        ],
        'olm_fallback_key': {
          'key_id': 'fb-1',
          'public_key': List<int>.filled(32, 7),
          'signature': List<int>.filled(64, 8),
        },
      });

  @override
  Future<void> markPrekeysPublished({required BigInt handleId}) async {
    markPublishedCalls++;
  }

  @override
  Future<bool> needsFallbackRotation({required BigInt handleId}) async {
    if (shouldFailNeedsFallback != null && shouldFailNeedsFallback!()) {
      throw StateError('Handle engine v2 #$handleId tidak ditemukan di registry');
    }
    return false;
  }

  @override
  Future<String> rotateFallbackKeyJson({
    required BigInt handleId,
    required String deviceId,
  }) async =>
      jsonEncode({
        'key_id': 'fb-rot',
        'public_key': List<int>.filled(32, 9),
        'signature': List<int>.filled(64, 10),
      });

  @override
  Future<bool> resetPeerSession({
    required BigInt handleId,
    required String peerUserId,
  }) async =>
      true;

  @override
  Future<String> computeSafetyNumber({
    required BigInt handleId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
  }) async =>
      '00000';

  @override
  Future<bool> initOutboundSession({
    required BigInt handleId,
    required String peerBundleJson,
    bool allowIdentityChange = false,
  }) async =>
      false;

  @override
  Future<String> encryptMessageJson({
    required BigInt handleId,
    required String peerUserId,
    required String roomId,
    required List<int> plaintext,
  }) async =>
      '{"v":2}';

  @override
  Future<List<int>> decryptEnvelopeJson({
    required BigInt handleId,
    required String messageId,
    required String peerUserId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
    required String envelopeJson,
  }) async =>
      utf8.encode('ok');

  @override
  Future<bool> ackMessagePersisted({
    required BigInt handleId,
    required String messageId,
  }) async =>
      true;

  @override
  Future<List<String>> listPendingStaged({required BigInt handleId}) async =>
      const [];

  @override
  Future<List<int>> sealSelfMessage({
    required BigInt handleId,
    required String roomId,
    required List<int> plaintext,
  }) async =>
      plaintext;

  @override
  Future<List<int>> openSelfMessage({
    required BigInt handleId,
    required String roomId,
    required List<int> blob,
  }) async =>
      blob;

  @override
  Future<({List<int> x25519, List<int> ed25519})> getLocalIdentity(
    BigInt handleId,
  ) async =>
      (x25519: List<int>.filled(32, 1), ed25519: List<int>.filled(32, 2));

  @override
  Future<V2VerifiedCallBundle> verifySignedIdentityBundle({
    required String bundleJson,
    required String expectedUserId,
    required int minExpectedEpoch,
    required int minExpectedSerial,
  }) async =>
      V2VerifiedCallBundle(
        userId: expectedUserId,
        deviceId: 'dev-fake',
        deviceEpoch: minExpectedEpoch < 1 ? 1 : minExpectedEpoch,
        bundleSerial: minExpectedSerial < 1 ? 1 : minExpectedSerial,
        x25519: List<int>.filled(32, 3),
        ed25519: List<int>.filled(32, 4),
      );

  @override
  Future<List<int>> signCallSdpV2({
    required BigInt handleId,
    required CallSdpV2CanonicalInput payload,
  }) async =>
      List<int>.filled(64, payload.sdpSha256.isEmpty ? 7 : payload.sdpSha256.first);

  @override
  Future<bool> verifyCallSdpV2({
    required CallSdpV2CanonicalInput payload,
    required List<int> signature,
  }) async =>
      signature.length == 64 &&
      signature.first ==
          (payload.sdpSha256.isEmpty ? 7 : payload.sdpSha256.first);
}

class _TestTransport implements ProtocolV2RemoteTransport {
  @override
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  ) async =>
      const PeerBundleLookupResult(status: PeerBundleLookupStatus.notFound);
  bool failEpoch = false;
  bool failPublish = false;
  int epoch = 1;

  @override
  Future<int> fetchActiveDeviceEpoch(String deviceId) async {
    if (failEpoch) throw StateError('Network unavailable');
    return epoch;
  }

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async =>
      {'olm_otk_count': 0, 'bundle_serial': null};

  @override
  Future<void> publishPrekeyBundle({
    required String deviceId,
    required int deviceEpoch,
    required int bundleSerial,
    required String identityX25519,
    required String identityEd25519,
    required String pqPk,
    required String bundleSignature,
    required List<Map<String, String>> olmOtks,
    required List<Map<String, String>> pqOpks,
    Map<String, String>? olmFallback,
  }) async {
    if (failPublish) throw StateError('RPC publish gagal');
  }

  @override
  Future<Map<String, dynamic>> claimPrekeyBundle(String targetProfileId) async =>
      {};

  @override
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String targetProfileId,
  ) async =>
      null;

  @override
  Future<Map<String, dynamic>?> fetchPeerSignedIdentityBundle(
    String targetProfileId,
  ) async =>
      null;

  @override
  Future<bool> hasPeerBundle(String targetProfileId) async => true;

  @override
  Future<bool> upgradeRoomEncryptionV2(String roomId) async => true;
}

class _TestTrust extends E2eeKeyTrustService {
  _TestTrust() : super.forTesting(secureStorage: const FlutterSecureStorage());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (call) async {
      if (call.method == 'getApplicationSupportDirectory') {
        return Directory.systemTemp.path;
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, null);
  });

  ProtocolV2Service buildService(_TestBridge bridge, _TestTransport transport) {
    final svc = ProtocolV2Service(
      bridge: bridge,
      transport: transport,
      secureStorage: const FlutterSecureStorage(),
      keyTrustService: _TestTrust(),
    );
    svc.protocolV2EnabledOverride = true;
    return svc;
  }

  group('Protocol v2 auto-lock & bootstrap recovery', () {
    test('bootstrap_gagal_saat_autolock_pulih_sesudah_unlock', () async {
      final bridge = _TestBridge();
      final transport = _TestTransport()..failEpoch = true;
      final svc = buildService(bridge, transport);

      // Wave 3 D-C4: local .redb opens before network sync; engine stays offline-ready.
      await svc.tryBootstrapForCurrentUser('alice');
      expect(svc.isEngineReady, isTrue);
      expect(svc.bootstrapStateNotifier.value.isReady, isTrue);

      // Opsi B: auto-lock closes v2 engine
      await svc.closeSession();
      expect(svc.isEngineReady, isFalse);
      expect(svc.bootstrapStateNotifier.value.phase,
          ProtocolV2BootstrapPhase.idle);

      // Network recovers and user unlocks PIN -> tryBootstrapForCurrentUser succeeds
      transport.failEpoch = false;
      await svc.tryBootstrapForCurrentUser('alice');
      expect(svc.isEngineReady, isTrue);
      expect(svc.bootstrapStateNotifier.value.isReady, isTrue);
    });

    test(
      'interleaving_closeSession_during_bootstrap_same_and_different_user_no_deadlock_no_parallel_init',
      () async {
        final bridge = _TestBridge();
        final transport = _TestTransport();
        final svc = buildService(bridge, transport);

        final initStarted = Completer<void>();
        final releaseInit = Completer<void>();
        bridge.onInit = (uid) async {
          if (!initStarted.isCompleted) initStarted.complete();
          if (uid == 'alice') {
            await releaseInit.future;
          }
        };

        // Start bootstrap for alice, pause inside initEngine
        final bootstrapFuture = svc.tryBootstrapForCurrentUser('alice');
        await initStarted.future;

        // Call closeSession mid-bootstrap -> must wait for init, then close, no parallel init
        final closeFuture = svc.closeSession();
        releaseInit.complete();
        await Future.wait([bootstrapFuture, closeFuture]);

        expect(bridge.maxConcurrentInits, 1);
        expect(svc.isEngineReady, isFalse);
        expect(
          svc.bootstrapStateNotifier.value.phase,
          ProtocolV2BootstrapPhase.idle,
        );

        // Reset hook and bootstrap for same user, then different user -> no deadlock
        bridge.onInit = null;
        await svc.tryBootstrapForCurrentUser('alice');
        expect(svc.isEngineReady, isTrue);
        expect(svc.bootstrapStateNotifier.value.isReady, isTrue);

        await svc.tryBootstrapForCurrentUser('bob', force: true);
        expect(svc.isEngineReady, isTrue);
        expect(svc.bootstrapStateNotifier.value.isReady, isTrue);
        expect(bridge.maxConcurrentInits, 1);
      },
    );

    test(
      'interleaving_tokenRefreshed_failed_in_background_then_resumed_unlock_recovers',
      () async {
        final bridge = _TestBridge();
        final transport = _TestTransport()..failPublish = true;
        final svc = buildService(bridge, transport);

        // Wave 3 D-C4: local store stays open while background publish waits for network.
        await svc.tryBootstrapForCurrentUser('alice');
        expect(svc.isEngineReady, isTrue);
        expect(svc.bootstrapStateNotifier.value.isReady, isTrue);

        // User resumes and unlocks with network restored -> force sync completes publish
        transport.failPublish = false;
        await svc.tryBootstrapForCurrentUser('alice', force: true);
        expect(svc.bootstrapStateNotifier.value.isReady, isTrue);
        expect(svc.isEngineReady, isTrue);
        expect(bridge.markPublishedCalls, greaterThanOrEqualTo(1));
      },
    );

    test('retryBootstrap_self_heals_once_when_rust_handle_missing', () async {
      final bridge = _TestBridge();
      final transport = _TestTransport();
      final svc = buildService(bridge, transport);

      // Initial healthy bootstrap
      await svc.tryBootstrapForCurrentUser('alice');
      expect(svc.isEngineReady, isTrue);
      expect(bridge.initCalls, 1);

      // Drop handle on first retry attempt only -> self-heals via close+reinit once
      var remainingFails = 1;
      bridge.shouldFailNeedsFallback = () {
        if (remainingFails > 0) {
          remainingFails--;
          return true;
        }
        return false;
      };
      final recovered = await svc.retryBootstrap();
      expect(recovered, isTrue);
      expect(svc.bootstrapStateNotifier.value.isReady, isTrue);
      expect(bridge.closeCalls, greaterThanOrEqualTo(1));
      expect(bridge.initCalls, 2);

      // If handle keeps failing twice, retry stops after 1 self-heal and returns false
      final initCallsBefore = bridge.initCalls;
      bridge.shouldFailNeedsFallback = () => true;
      final failed = await svc.retryBootstrap();
      expect(failed, isFalse);
      expect(svc.bootstrapStateNotifier.value.hasFailed, isTrue);
      expect(bridge.initCalls, initCallsBefore + 1);
    });

    test(
      'structural_guards_opsi_b_zeroize_generation_token_and_decoy_gate',
      () {
        final v2Src = File(
          'lib/data/services/protocol_v2_service.dart',
        ).readAsStringSync();
        expect(v2Src, contains('int _bootstrapGeneration = 0;'));
        expect(v2Src, contains('void _setBootstrapState('));
        expect(v2Src, contains('Future<void> _closeEngineOnly('));
        expect(v2Src, contains('Future<void>? _inFlightClose;'));

        final autoLockSrc = File(
          'lib/features/auth/providers/auto_lock_provider.dart',
        ).readAsStringSync();
        expect(
          'ProtocolV2TeardownReason.autoLock'.allMatches(autoLockSrc).length,
          2,
        );

        final appSrc = File('lib/app.dart').readAsStringSync();
        expect(appSrc, contains('runSerializedTeardown('));
        expect(appSrc, contains('teardownAtomically('));
        expect(appSrc, contains('ProtocolV2TeardownReason.pause'));
        expect(appSrc, contains('!currentAuth.isGuestActive'));
        expect(appSrc, contains('LocalMessageDatabase.instance.isDecoy'));
        expect(appSrc, contains('tryBootstrapForCurrentUser(uid)'));

        final pinSrc = File(
          'lib/features/auth/screens/pin_screen.dart',
        ).readAsStringSync();
        // Teardown guest terpusat di transisi sesi validatePIN
        // (desain ulang C6), bukan lagi per layar pin.
        final authSrc = File(
          'lib/features/auth/providers/auth_provider.dart',
        ).readAsStringSync();
        expect(authSrc, contains('ProtocolV2TeardownReason.guestSwitch'));
        expect(pinSrc, isNot(contains('ProtocolV2TeardownReason.guestSwitch')));
        expect(
          pinSrc,
          contains('MasterSessionBootstrap.bootstrapV2AndRecoverStaged('),
        );

        final bootstrapSrc = File(
          'lib/features/auth/services/master_session_bootstrap.dart',
        ).readAsStringSync();
        expect(bootstrapSrc, contains('tryBootstrapForCurrentUser('));
        expect(bootstrapSrc, contains('recoverStagedV2Messages('));
      },
    );
  });
}
