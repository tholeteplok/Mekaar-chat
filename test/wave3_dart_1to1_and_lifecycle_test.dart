import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/location_payload.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/app_lifecycle_grace_coordinator.dart';
import 'package:mekaar_chat/data/services/device_identity_service.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_control_events.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/system_control_payload_guard.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Wave3Bridge implements ProtocolV2NativeBridge {
  int initCalls = 0;
  int closeCalls = 0;
  int refillCalls = 0;
  int markPublishedCalls = 0;
  int ackCalls = 0;
  List<String> pendingStagedIds = [];
  Map<String, dynamic>? lastInitOutboundPayload;
  String? lastDecryptContextJson;
  List<int> localX25519 = List<int>.filled(32, 1);
  List<int> localEd25519 = List<int>.filled(32, 2);

  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async {
    initCalls++;
    return BigInt.from(initCalls);
  }

  @override
  Future<void> closeEngine({
    required BigInt handleId,
    required BigInt? masterKeySlotId,
  }) async {
    closeCalls++;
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
          'x25519': localX25519,
          'ed25519': localEd25519,
        },
        'pq_pk': List<int>.filled(1184, 3),
        'signature': List<int>.filled(64, 4),
      });

  @override
  Future<String> refillPrekeysJson({
    required BigInt handleId,
    required String deviceId,
    required int targetCount,
  }) async {
    refillCalls++;
    return jsonEncode({
      'olm_one_time_keys': [
        {
          'key_id': 'otk-fresh-1',
          'public_key': List<int>.filled(32, 9),
          'signature': List<int>.filled(64, 8),
        },
      ],
      'olm_fallback_key': {
        'key_id': 'fb:fresh-1',
        'public_key': List<int>.filled(32, 12),
        'signature': List<int>.filled(64, 13),
      },
    });
  }

  @override
  Future<void> markPrekeysPublished({required BigInt handleId}) async {
    markPublishedCalls++;
  }

  @override
  Future<bool> needsFallbackRotation({required BigInt handleId}) async => false;

  @override
  Future<String> rotateFallbackKeyJson({
    required BigInt handleId,
    required String deviceId,
  }) async =>
      jsonEncode({
        'key_id': 'fb:rot-1',
        'public_key': List<int>.filled(32, 14),
        'signature': List<int>.filled(64, 15),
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
      '11111 22222 33333 44444 55555 66666 77777 88888 99999 00000 12345 67890';

  @override
  Future<bool> initOutboundSession({
    required BigInt handleId,
    required String peerBundleJson,
    bool allowIdentityChange = false,
  }) async {
    lastInitOutboundPayload = jsonDecode(peerBundleJson) as Map<String, dynamic>;
    return false;
  }

  @override
  Future<String> encryptMessageJson({
    required BigInt handleId,
    required String peerUserId,
    required String roomId,
    required List<int> plaintext,
  }) async =>
      '{"v":2,"ct":"mock"}';

  @override
  Future<List<int>> decryptEnvelopeJson({
    required BigInt handleId,
    required String messageId,
    required String peerUserId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
    required String envelopeJson,
  }) async {
    lastDecryptContextJson = envelopeJson;
    return utf8.encode('pesan-ok');
  }

  @override
  Future<bool> ackMessagePersisted({
    required BigInt handleId,
    required String messageId,
  }) async {
    ackCalls++;
    pendingStagedIds.remove(messageId);
    return true;
  }

  @override
  Future<List<String>> listPendingStaged({required BigInt handleId}) async =>
      List<String>.from(pendingStagedIds);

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

class _Wave3Transport implements ProtocolV2RemoteTransport {
  @override
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  ) async =>
      const PeerBundleLookupResult(status: PeerBundleLookupStatus.notFound);
  Map<String, dynamic> prekeyCounts = {
    'olm_otk_count': 25,
    'bundle_serial': 3,
    'device_id': 'dev-old',
    'device_epoch': 1,
    'has_olm_fallback': true,
  };
  int publishCalls = 0;
  int epochFetchCalls = 0;
  bool offline = false;

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async {
    if (offline) throw const SocketException('offline');
    return prekeyCounts;
  }

  @override
  Future<int> fetchActiveDeviceEpoch(String deviceId) async {
    epochFetchCalls++;
    if (offline) throw const SocketException('offline');
    return 2;
  }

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
    if (offline) throw const SocketException('offline');
    publishCalls++;
  }

  @override
  Future<Map<String, dynamic>> claimPrekeyBundle(String targetProfileId) async =>
      {
        'profile_id': targetProfileId,
        'device_id': 'dev-peer',
        'device_epoch': 1,
        'bundle_version': 2,
        'bundle_serial': 1,
        'identity_x25519': base64Encode(List<int>.filled(32, 1)),
        'identity_ed25519': base64Encode(List<int>.filled(32, 2)),
        'olm_otk': {
          'key_id': 'otk-peer-1',
          'public_key': base64Encode(List<int>.filled(32, 9)),
          'signature': base64Encode(List<int>.filled(64, 8)),
        },
        'pq_pk': base64Encode(List<int>.filled(1184, 3)),
        'bundle_signature': base64Encode(List<int>.filled(64, 4)),
      };

  @override
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String targetProfileId,
  ) async =>
      (
        x25519: List<int>.filled(32, 1),
        ed25519: List<int>.filled(32, 2),
      );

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    DeviceIdentityService.resetCache();
  });

  group('Wave 3 — Dart 1:1 & Lifecycle', () {
    test('edit_v2_hilang_tidak_ditimpa_v1_walau_flag_mati', () {
      // Baris/room v2 wajib tetap terdeteksi & terlindungi walau ENABLE_PROTOCOL_V2=false.
      expect(
        ChatRepository.isV2ProtectedRow(
          roomEncryptionVersion: 2,
          rowEncryptionVersion: 0,
          rawContent: 'plain',
        ),
        isTrue,
      );
      expect(
        ChatRepository.isV2ProtectedRow(
          roomEncryptionVersion: 0,
          rowEncryptionVersion: 2,
          rawContent: 'plain',
        ),
        isTrue,
      );
      expect(
        ChatRepository.isV2ProtectedRow(
          roomEncryptionVersion: 0,
          rowEncryptionVersion: 0,
          rawContent: '{"header":{"v":2},"ciphertext":"abc"}',
        ),
        isTrue,
      );
      expect(
        ChatRepository.isV2ProtectedRow(
          roomEncryptionVersion: 1,
          rowEncryptionVersion: 1,
          rawContent: '{"v":1,"ct":"abc"}',
        ),
        isFalse,
      );

      // Edit append-only & live-location stop-sharing (expiresAtMs menyusut) diterapkan benar.
      final createdAt = DateTime.parse('2026-12-29T00:00:00Z');
      final original = Message(
        id: 'm-1',
        roomId: 'r-1',
        senderId: 'u-alice',
        content: 'awal',
        type: MessageType.text,
        createdAt: createdAt,
        updatedAt: createdAt,
        isEncrypted: true,
        encryptionVersion: 2,
      );
      final editEnv = V2AppendOnlyEnvelope.edit(
        targetMessageId: 'm-1',
        newBody: 'sudah diedit',
        editedAtMs: createdAt.millisecondsSinceEpoch + 5000,
      );
      expect(
        SystemControlPayloadGuard.isV2AppendOnlyControlPayload(
          editEnv.encodeJson(),
        ),
        isTrue,
      );
      expect(
        SystemControlPayloadGuard.isSystemControlMessage(
          type: MessageType.system,
          content: editEnv.encodeJson(),
          isControlEvent: true,
        ),
        isTrue,
      );
      final edited = applyAppendOnlyControlEventToMessage(
        target: original,
        event: editEnv,
        actorUserId: 'u-alice',
      );
      expect(edited.content, 'sudah diedit');
      expect(edited.editedAt, isNotNull);

      // Stop sharing dini dengan isActive:false dan expiresAtMs lebih kecil wajib diterima.
      final startMs = DateTime.parse('2026-12-29T01:00:00Z').millisecondsSinceEpoch;
      final currentLoc = <String, V2LiveLocationPoint>{
        'loc-1': V2LiveLocationPoint(
          sessionId: 'loc-1',
          lat: -6.2,
          lng: 106.8,
          accuracyM: 5,
          expiresAtMs: startMs + 3600000,
          updatedAtMs: startMs,
          isActive: true,
        ),
      };
      final stopEnv = V2AppendOnlyEnvelope.liveLocationUpdate(
        sessionId: 'loc-1',
        lat: -6.2,
        lng: 106.8,
        accuracyM: 5,
        expiresAtMs: startMs + 10000,
        updatedAtMs: startMs + 10000,
        isActive: false,
      );
      final afterStop = applyLiveLocationEvent(
        current: currentLoc,
        event: stopEnv,
        nowMs: startMs + 10000,
      );
      expect(afterStop.containsKey('loc-1'), isFalse);

      final parsedLoc = LocationPayload.tryParse(
        LocationPayload.formatLive(
          lat: -6.2,
          lng: 106.8,
          expiresAtUtc: DateTime.fromMillisecondsSinceEpoch(
            startMs + 10000,
            isUtc: true,
          ),
          updatedAtUtc: DateTime.fromMillisecondsSinceEpoch(
            startMs + 10000,
            isUtc: true,
          ),
        ),
      );
      expect(parsedLoc?.isLive, isTrue);
    });

    test('reinstall_deadlock_otk_lama_dan_fallback_segar', () async {
      final bridge = _Wave3Bridge();
      final transport = _Wave3Transport()
        ..prekeyCounts = {
          'olm_otk_count': 25, // >= 20 OTK lama dari perangkat sebelumnya!
          'bundle_serial': 3,
          'device_id': 'dev-old',
          'device_epoch': 1,
          'has_olm_fallback': true,
        };
      final service = ProtocolV2Service(bridge: bridge, transport: transport)
        ..protocolV2EnabledOverride = true;
      await service.ensureInitialized(
        userId: 'u-alice',
        dbPath: '/tmp/w3_reinstall.redb',
      );

      final published = await service.publishAndRefillPrekeys(
        deviceId: 'dev-new',
        deviceEpoch: 2,
      );
      expect(published, isTrue);
      expect(bridge.refillCalls, 1);
      expect(transport.publishCalls, 1);
      expect(bridge.markPublishedCalls, 1);

      // ensurePeerSession membungkus context expected_peer_user_id secara kompatibel mundur.
      await service.ensurePeerSession(peerUserId: 'peer-bob');
      expect(
        bridge.lastInitOutboundPayload?['expected_peer_user_id'],
        'peer-bob',
      );
      expect(bridge.lastInitOutboundPayload?['bundle'], isA<Map>());

      // decryptDirectEnvelope meneruskan expected_room_id & expected_sender_id.
      await service.decryptDirectEnvelope(
        messageId: 'm-ctx',
        peerUserId: 'peer-bob',
        peerX25519: List<int>.filled(32, 1),
        peerEd25519: List<int>.filled(32, 2),
        envelopeJson: '{"v":2}',
        expectedRoomId: 'room-1',
        expectedSenderId: 'peer-bob',
      );
      final ctx = jsonDecode(bridge.lastDecryptContextJson!) as Map<String, dynamic>;
      expect(ctx['expected_room_id'], 'room-1');
      expect(ctx['expected_sender_id'], 'peer-bob');
    });

    test('engine_tidak_hidup_saat_terkunci_dan_isolasi_guest_vault', () {
      final authProviderSrc =
          File('lib/features/auth/providers/auth_provider.dart').readAsStringSync();
      final pinScreenSrc =
          File('lib/features/auth/screens/pin_screen.dart').readAsStringSync();
      final listenerSrc = File(
        'lib/features/chat/providers/message_notification_listener.dart',
      ).readAsStringSync();
      final chatRepoSrc =
          File('lib/data/repositories/chat_repository.dart').readAsStringSync();
      final chatScreenSrc =
          File('lib/features/chat/screens/chat_screen.dart').readAsStringSync();

      // D-C3: AuthProvider tidak menghidupkan engine v2 saat layar terkunci.
      expect(authProviderSrc, isNot(contains('tryBootstrapForCurrentUser')));
      // Guest non-vault tidak lagi diblokir oleh `!isDecoy &&` pada PIN unlock.
      expect(pinScreenSrc, isNot(contains('!isDecoy &&')));
      // Listener menahan dekripsi saat lock screen aktif & pakai cloak self-echo aman.
      expect(listenerSrc, contains('isLockScreenActive'));
      expect(listenerSrc, contains('cloakCheckUserId'));
      // Inbox & legacy melewati dekripsi preview saat room tersembunyi di Guest.
      expect(chatRepoSrc, contains('isRoomCloaked'));
      // Grep pemanggil nyata D-H2 & D-H4.
      expect(chatScreenSrc, contains('showDowngradeConfirmation'));
      expect(chatRepoSrc, contains('drainPendingStaged'));
    });

    test('hapus_akun_bersihkan_redb_dan_master_key_dan_rotasi_device_id', () async {
      final tempDir = await Directory.systemTemp.createTemp('mekaar_w3_wipe_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async {
        if (call.method == 'getApplicationSupportDirectory') {
          return tempDir.path;
        }
        return null;
      });
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final dbFile = File('${tempDir.path}/protocol_v2_u_del.redb');
      final walFile = File('${dbFile.path}-wal');

      final bridge = _Wave3Bridge();
      final trust = E2eeKeyTrustService.forTesting(
        secureStorage: const FlutterSecureStorage(),
      );
      await trust.markVerified(
        ownerUserId: 'u_del',
        peerUserId: 'peer_1',
        currentFingerprint: 'AA:BB',
        namespace: KeyTrustNamespace.v2,
      );

      final service = ProtocolV2Service(
        bridge: bridge,
        transport: _Wave3Transport(),
        keyTrustService: trust,
      );
      await service.ensureInitialized(userId: 'u_del', dbPath: dbFile.path);
      await dbFile.writeAsBytes([1, 2, 3]);
      await walFile.writeAsBytes([4, 5, 6]);
      expect(await dbFile.exists(), isTrue);

      await service.wipeLocalAccountData('u_del');
      expect(await dbFile.exists(), isFalse);
      expect(await walFile.exists(), isFalse);

      final trustAfter = await trust.evaluatePeerFingerprint(
        ownerUserId: 'u_del',
        peerUserId: 'peer_1',
        currentFingerprint: 'AA:BB',
        namespace: KeyTrustNamespace.v2,
      );
      expect(trustAfter.isVerified, isFalse);

      // D-C5: device_id wajib berganti saat ganti akun / logout.
      final devA = await DeviceIdentityService.getDeviceId(forUserId: 'u-alice');
      final devSame = await DeviceIdentityService.getDeviceId(forUserId: 'u-alice');
      expect(devSame, devA);
      final devB = await DeviceIdentityService.getDeviceId(forUserId: 'u-bob');
      expect(devB, isNot(equals(devA)));
      final devRotated =
          await DeviceIdentityService.rotateDeviceId(newOwnerUserId: 'u-carol');
      expect(devRotated, isNot(equals(devB)));
      expect(await DeviceIdentityService.getOwnerUserId(), 'u-carol');
    });

    test('interleaving_grace_picker_dan_teardown_serial', () async {
      final order = <String>[];
      final coord = AppLifecycleGraceCoordinator.instance..resetForTesting();
      addTearDown(coord.resetForTesting);

      // Selama alur picker galeri aktif, pause tidak menutup engine.
      await coord.runWithExternalFlow(() async {
        await coord.runSerializedTeardown(
          forceImmediate: false,
          closeV2Session: () async => order.add('close_during_picker'),
          zeroizeAllKeys: () async => order.add('zero_during_picker'),
          lockVault: () async => order.add('lock_during_picker'),
        );
      });
      expect(order, isEmpty);

      // forceImmediate (detached) atau tanpa picker: wajib serial close -> zeroize -> lock.
      await coord.runSerializedTeardown(
        forceImmediate: true,
        closeV2Session: () async {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          order.add('close');
        },
        zeroizeAllKeys: () async => order.add('zeroize'),
        lockVault: () async => order.add('lock'),
      );
      expect(order, ['close', 'zeroize', 'lock']);
    });

    test('interleaving_resume_offline_dan_key_corrupt_tidak_timpa_redb', () async {
      final tempDir = await Directory.systemTemp.createTemp('mekaar_w3_off_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final dbFile = File('${tempDir.path}/u_off.redb');
      final bridge = _Wave3Bridge();
      final transport = _Wave3Transport();
      final service = ProtocolV2Service(bridge: bridge, transport: transport)
        ..protocolV2EnabledOverride = true;

      // Bootstrap awal online menulis master key & redb.
      await service.bootstrapSession(
        userId: 'u_off',
        dbPath: dbFile.path,
        deviceId: 'dev-1',
        deviceEpoch: 1,
      );
      await dbFile.writeAsBytes([9, 9, 9]);
      await service.closeSession();

      // Resume offline: engine tetap terbuka lokal tanpa membuang pekerjaan.
      transport.offline = true;
      await service.tryBootstrapForCurrentUser(
        'u_off',
        dbPathOverride: dbFile.path,
      );
      expect(service.isEngineReady, isTrue);

      // Jika master key hilang sementara .redb masih ada -> fail-closed (tidak ditimpa diam-diam).
      await service.closeSession();
      FlutterSecureStorage.setMockInitialValues({});
      await expectLater(
        () => service.ensureInitialized(userId: 'u_off', dbPath: dbFile.path),
        throwsA(isA<StateError>()),
      );
    });
  });
}
