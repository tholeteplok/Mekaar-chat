import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_decryption_coordinator.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';

class _InMemorySecureStorage extends FlutterSecureStorage {
  _InMemorySecureStorage({this.failReadKeys = const {}});

  final Map<String, String> data = {};
  final Set<String> failReadKeys;
  int writeCalls = 0;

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
    if (failReadKeys.contains(key)) {
      throw StateError('Simulated Keystore read failure for $key');
    }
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
    writeCalls++;
    if (value == null) {
      data.remove(key);
    } else {
      data[key] = value;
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
    data.remove(key);
  }
}

class _SimV2Bridge implements ProtocolV2NativeBridge {
  int initOutboundCalls = 0;
  int resetPeerSessionCalls = 0;
  int verifyBundleCalls = 0;
  List<int>? lastInitX25519;
  int? lastMinBundleEpochPassed;
  int? lastMinBundleSerialPassed;
  final List<String> events = [];

  bool hasSession = false;
  ({List<int> x25519, List<int> ed25519})? activeSessionIdentity;
  Future<List<int>> Function(
    String messageId,
    String peerUserId,
    List<int> x,
    List<int> ed,
    String envelopeJson,
  )? onDecrypt;

  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async =>
      BigInt.one;

  @override
  Future<void> closeEngine({
    required BigInt handleId,
    required BigInt? masterKeySlotId,
  }) async {}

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
            'public_key': List<int>.filled(32, 9),
            'signature': List<int>.filled(64, 8),
          },
        ],
      });

  @override
  Future<void> markPrekeysPublished({required BigInt handleId}) async {}

  @override
  Future<bool> needsFallbackRotation({required BigInt handleId}) async => false;

  @override
  Future<String> rotateFallbackKeyJson({
    required BigInt handleId,
    required String deviceId,
  }) async =>
      '{}';

  @override
  Future<bool> resetPeerSession({
    required BigInt handleId,
    required String peerUserId,
  }) async {
    events.add('reset');
    resetPeerSessionCalls++;
    final had = hasSession;
    hasSession = false;
    activeSessionIdentity = null;
    return had;
  }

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
    initOutboundCalls++;
    final req = jsonDecode(peerBundleJson) as Map<String, dynamic>;
    lastMinBundleEpochPassed = req['min_bundle_epoch'] as int?;
    lastMinBundleSerialPassed = req['min_bundle_serial'] as int?;
    final bundle = req['bundle'] as Map<String, dynamic>;
    final id = bundle['identity'] as Map<String, dynamic>;
    final x = (id['x25519'] as List).cast<int>();
    final ed = (id['ed25519'] as List).cast<int>();
    lastInitX25519 = x;
    final changed = activeSessionIdentity != null &&
        activeSessionIdentity!.x25519.toString() != x.toString();
    hasSession = true;
    activeSessionIdentity = (x25519: x, ed25519: ed);
    return changed;
  }

  @override
  Future<String> encryptMessageJson({
    required BigInt handleId,
    required String peerUserId,
    required String roomId,
    required List<int> plaintext,
  }) async {
    if (!hasSession) {
      throw StateError('Sesi v2 untuk peer $peerUserId belum ada');
    }
    return '{"v":2}';
  }

  @override
  Future<List<int>> decryptEnvelopeJson({
    required BigInt handleId,
    required String messageId,
    required String peerUserId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
    required String envelopeJson,
  }) async {
    events.add('decrypt:$messageId');
    if (onDecrypt != null) {
      return onDecrypt!(
        messageId,
        peerUserId,
        peerX25519,
        peerEd25519,
        envelopeJson,
      );
    }
    final wrapper = jsonDecode(envelopeJson) as Map<String, dynamic>;
    final env = wrapper['envelope'] as Map<String, dynamic>;
    final header = env['header'] as Map<String, dynamic>;
    final isPreKey = header['olm_is_prekey'] == true;
    final epoch = (header['pq_epoch'] as num?)?.toInt() ?? 1;
    if (!hasSession) {
      if (!isPreKey || epoch != 1) {
        throw StateError(
          'Pesan pertama sesi v2 wajib berupa PreKey pada PQ epoch 1',
        );
      }
      hasSession = true;
      activeSessionIdentity = (x25519: peerX25519, ed25519: peerEd25519);
      return utf8.encode('decrypted:$messageId');
    }
    if (activeSessionIdentity!.x25519.toString() != peerX25519.toString()) {
      throw StateError(
        'PEER_IDENTITY_CHANGED: Identitas lawan tidak cocok dengan sesi aktif',
      );
    }
    return utf8.encode('decrypted:$messageId');
  }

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
  }) async {
    verifyBundleCalls++;
    final map = jsonDecode(bundleJson) as Map<String, dynamic>;
    final ep = (map['device_epoch'] as num).toInt();
    final ser = (map['serial'] as num).toInt();
    if (ep < minExpectedEpoch ||
        (ep == minExpectedEpoch && ser < minExpectedSerial)) {
      throw StateError(
        'Rollback bundle ditolak: ($ep, $ser) < ($minExpectedEpoch, $minExpectedSerial)',
      );
    }
    final id = map['identity'] as Map<String, dynamic>;
    return V2VerifiedCallBundle(
      userId: expectedUserId,
      deviceId: map['device_id'] as String,
      deviceEpoch: ep,
      bundleSerial: ser,
      x25519: (id['x25519'] as List).cast<int>(),
      ed25519: (id['ed25519'] as List).cast<int>(),
    );
  }

  @override
  Future<List<int>> signCallSdpV2({
    required BigInt handleId,
    required CallSdpV2CanonicalInput payload,
  }) async =>
      List<int>.filled(64, 7);

  @override
  Future<bool> verifyCallSdpV2({
    required CallSdpV2CanonicalInput payload,
    required List<int> signature,
  }) async =>
      true;
}

class _SimV2Transport implements ProtocolV2RemoteTransport {
  ({List<int> x25519, List<int> ed25519}) peerIdentity = (
    x25519: List<int>.filled(32, 10),
    ed25519: List<int>.filled(32, 11),
  );
  int bundleEpoch = 2;
  int bundleSerial = 3;
  bool failStrictLookup = false;
  bool returnStrictBundle = true;
  bool failClaim = false;
  ({List<int> x25519, List<int> ed25519})? claimIdentityOverride;
  int? claimEpochOverride;
  int? claimSerialOverride;

  Map<String, dynamic> _bundleRow(String targetProfileId) => {
        'profile_id': targetProfileId,
        'device_id': 'dev-peer',
        'device_epoch': bundleEpoch,
        'bundle_version': 2,
        'bundle_serial': bundleSerial,
        'identity_x25519': base64Encode(peerIdentity.x25519),
        'identity_ed25519': base64Encode(peerIdentity.ed25519),
        'pq_pk': base64Encode(List<int>.filled(1184, 22)),
        'bundle_signature': base64Encode(List<int>.filled(64, 23)),
      };

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async =>
      {'olm_otk_count': 50, 'bundle_serial': 1};

  @override
  Future<int> fetchActiveDeviceEpoch(String deviceId) async => 1;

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
  }) async {}

  @override
  Future<Map<String, dynamic>> claimPrekeyBundle(String targetProfileId) async {
    if (failClaim) throw StateError('claim_failed');
    final id = claimIdentityOverride ?? peerIdentity;
    return {
      'profile_id': targetProfileId,
      'device_id': 'dev-peer',
      'device_epoch': claimEpochOverride ?? bundleEpoch,
      'bundle_version': 2,
      'bundle_serial': claimSerialOverride ?? bundleSerial,
      'identity_x25519': base64Encode(id.x25519),
      'identity_ed25519': base64Encode(id.ed25519),
      'olm_otk': {
        'key_id': 'otk-peer-1',
        'public_key': base64Encode(List<int>.filled(32, 20)),
        'signature': base64Encode(List<int>.filled(64, 21)),
      },
      'pq_pk': base64Encode(List<int>.filled(1184, 22)),
      'bundle_signature': base64Encode(List<int>.filled(64, 23)),
    };
  }

  @override
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String targetProfileId,
  ) async =>
      peerIdentity;

  @override
  Future<Map<String, dynamic>?> fetchPeerSignedIdentityBundle(
    String targetProfileId,
  ) async =>
      _bundleRow(targetProfileId);

  @override
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  ) async {
    if (failStrictLookup) {
      return const PeerBundleLookupResult(
        status: PeerBundleLookupStatus.networkError,
        error: 'offline',
      );
    }
    if (!returnStrictBundle) {
      return const PeerBundleLookupResult(
        status: PeerBundleLookupStatus.notFound,
      );
    }
    return PeerBundleLookupResult(
      status: PeerBundleLookupStatus.found,
      row: _bundleRow(targetProfileId),
    );
  }

  @override
  Future<bool> hasPeerBundle(String targetProfileId) async => true;

  @override
  Future<bool> upgradeRoomEncryptionV2(String roomId) async => true;
}

String _v2EnvelopeJson({
  required String senderId,
  required String roomId,
  required bool isPreKey,
  int pqEpoch = 1,
}) =>
    jsonEncode({
      'header': {
        'v': 2,
        'sender_id': senderId,
        'room_id': roomId,
        'pq_epoch': pqEpoch,
        'olm_is_prekey': isPreKey,
      },
      'nonce': List<int>.filled(24, 1),
      'ciphertext': List<int>.filled(32, 2),
    });

Message _makeDirectMsg({
  required String id,
  required String roomId,
  required String senderId,
  required String content,
  int encryptionVersion = 2,
}) {
  final now = DateTime.parse('2026-12-31T10:00:00Z');
  return Message(
    id: id,
    roomId: roomId,
    senderId: senderId,
    content: content,
    type: MessageType.text,
    isEncrypted: true,
    encryptionVersion: encryptionVersion,
    createdAt: now,
    updatedAt: now,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    E2eeService.instance.resetCacheForTest();
    DirectDecryptDiagnosticsLog.clearForTest();
  });

  tearDown(() {
    E2eeService.instance.resetCacheForTest();
    DirectDecryptDiagnosticsLog.clearForTest();
  });

  group('Brief perbaikan dekripsi 1:1 sesudah verifikasi', () {
    test('publish_gagal_lalu_restart_tidak_terjebak_guard', () async {
      final storage = _InMemorySecureStorage();
      var serverPub = 'old_server_pub_b64';
      var failPublish = true;
      var publishAttempts = 0;

      E2eeService.instance.secureStorageOverrideForTest = storage;
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.skipCleanSlateCheckForTest = true;
      E2eeService.instance.fetchOwnProfileRowOverrideForTest = (_) async => {
            'e2ee_public_key': serverPub,
            'ed25519_identity_key': null,
          };
      E2eeService.instance.updateOwnProfileRowOverrideForTest =
          (uid, patch) async {
        if (!patch.containsKey('e2ee_public_key')) {
          return {'id': uid, ...patch};
        }
        publishAttempts++;
        if (failPublish) {
          return null; // simulasi 0-baris / gagal verifikasi .select()
        }
        serverPub = patch['e2ee_public_key'] as String;
        return {'id': uid, 'e2ee_public_key': serverPub};
      };

      // Boot pertama: identitas segar dibuat, publish gagal -> publishPending tersimpan.
      await E2eeService.instance.ensureIdentity();
      final generatedPub = E2eeService.instance.myPublicKeyB64!;
      expect(publishAttempts, 1);
      expect(E2eeService.instance.identityStatusNotifier.value.isPublishPending, isTrue);
      expect(storage.data['e2ee_pub_pending_v1_u-alice'], generatedPub);
      expect(serverPub, 'old_server_pub_b64');

      // Simulasi restart aplikasi (RAM bersih, secure storage tetap ada) saat jaringan pulih.
      E2eeService.instance.clearSession();
      failPublish = false;
      await E2eeService.instance.ensureIdentity();

      expect(publishAttempts, 2);
      expect(serverPub, generatedPub);
      expect(E2eeService.instance.identityStatusNotifier.value.isSynced, isTrue);
      expect(storage.data.containsKey('e2ee_pub_pending_v1_u-alice'), isFalse);
    });

    test('perangkat_lama_sesudah_publikasi_baru_diblokir_terang', () async {
      final storage = _InMemorySecureStorage();
      final x = X25519();
      final oldDeviceKp = await x.newKeyPair();
      final newDeviceKp = await x.newKeyPair();
      final peerKp = await x.newKeyPair();
      final oldPriv = await oldDeviceKp.extractPrivateKeyBytes();
      final oldPubB64 = base64Encode((await oldDeviceKp.extractPublicKey()).bytes);
      final newPubB64 = base64Encode((await newDeviceKp.extractPublicKey()).bytes);
      final peerPubB64 = base64Encode((await peerKp.extractPublicKey()).bytes);

      // Perangkat lama punya private key lokal lama TANPA flag publishPending.
      storage.data['e2ee_identity_private_v1_u-alice'] = base64Encode(oldPriv);

      E2eeService.instance.secureStorageOverrideForTest = storage;
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.skipCleanSlateCheckForTest = true;
      E2eeService.instance.listActiveRoomParticipantIdsOverrideForTest =
          (_, _) async => ['u-alice', 'u-bob'];
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async => (
            found: true,
            publicKeyB64: peerPubB64,
          );
      E2eeService.instance.fetchOwnProfileRowOverrideForTest = (_) async => {
            'e2ee_public_key': newPubB64,
            'ed25519_identity_key': 'ed_server',
          };
      var updateCalls = 0;
      E2eeService.instance.updateOwnProfileRowOverrideForTest = (uid, patch) async {
        updateCalls++;
        return {'id': uid, ...patch};
      };

      await E2eeService.instance.ensureIdentity();
      final status = E2eeService.instance.identityStatusNotifier.value;
      expect(status.isConflict, isTrue);
      expect(
        status.localFingerprint,
        E2eeService.getPublicKeyFingerprint(oldPubB64),
      );
      expect(
        status.serverFingerprint,
        E2eeService.getPublicKeyFingerprint(newPubB64),
      );
      // Tidak boleh diam-diam menimpa server.
      expect(updateCalls, 0);

      // Kirim wajib ditolak terang (bukan lanjut dengan kunci tergantikan).
      await expectLater(
        () => E2eeService.instance.encryptForRoom('room-1', 'rahasia'),
        throwsA(isA<E2eeIdentityConflictException>()),
      );

      // Terima wajib ditolak terang dengan kode sebab terstruktur.
      final fakeEnv = jsonEncode({
        'v': 1,
        'a': E2eeService.algorithmName,
        'ct': base64Encode(List<int>.filled(48, 7)),
      });
      final dec = await E2eeService.instance.decryptForRoomDetailed(
        'room-1',
        fakeEnv,
      );
      expect(dec.isUndecryptable, isTrue);
      expect(dec.isPermanentFailure, isFalse);
      expect(dec.reason, DirectDecryptFailureReason.v1IdentityConflictBlocked);
    });

    test('error_baca_secure_storage_tidak_merotasi_identitas', () async {
      final storage = _InMemorySecureStorage(
        failReadKeys: {'e2ee_identity_private_v1_u-alice'},
      );
      var publishCalls = 0;
      E2eeService.instance.secureStorageOverrideForTest = storage;
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.skipCleanSlateCheckForTest = true;
      E2eeService.instance.updateOwnProfileRowOverrideForTest = (uid, patch) async {
        publishCalls++;
        return {'id': uid, ...patch};
      };

      await expectLater(
        () => E2eeService.instance.ensureIdentity(),
        throwsA(isA<E2eeStorageReadException>()),
      );
      expect(storage.writeCalls, 0);
      expect(publishCalls, 0);
      expect(
        E2eeService.instance.identityStatusNotifier.value.isStorageError,
        isTrue,
      );
    });

    test('accept_verified_unchanged_identity_preserves_converged_session',
        () async {
      final bridge = _SimV2Bridge();
      final transport = _SimV2Transport();
      final trustStorage = _InMemorySecureStorage();
      final trust = E2eeKeyTrustService.forTesting(secureStorage: trustStorage);
      final service = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: _InMemorySecureStorage(),
        keyTrustService: trust,
      );
      await service.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/v2_keep.redb');

      // Bangun sesi sehat dengan identitas peer (10, 11).
      await service.ensurePeerSession(peerUserId: 'peer-bob');
      final initBefore = bridge.initOutboundCalls;
      expect(bridge.hasSession, isTrue);

      final xFp = E2eeService.getPublicKeyFingerprint(
        base64Encode(transport.peerIdentity.x25519),
      );
      final edFp = E2eeService.getPublicKeyFingerprint(
        base64Encode(transport.peerIdentity.ed25519),
      );

      final res = await service.acceptVerifiedPeerIdentityChange(
        'peer-bob',
        expectedX25519Fingerprint: xFp,
        expectedEd25519Fingerprint: edFp,
        markAsVerified: true,
      );
      expect(res.status, VerifiedPeerAcceptStatus.preservedHealthySession);
      expect(res.sessionWasReset, isFalse);
      expect(bridge.resetPeerSessionCalls, 0);
      expect(bridge.initOutboundCalls, initBefore);
      expect(bridge.hasSession, isTrue);

      // Trust store diperbarui menjadi verified dengan lantai anti-rollback terjaga.
      final rec = await trust.readRecordStrict(
        ownerUserId: 'u-alice',
        peerUserId: 'peer-bob',
        namespace: KeyTrustNamespace.v2,
      );
      expect(rec?.isVerified, isTrue);
      expect(rec?.maxVerifiedBundleEpoch, 2);
      expect(rec?.maxVerifiedBundleSerial, 3);
    });

    test('accept_verified_changed_identity_then_inbound_prekey_decrypts',
        () async {
      final bridge = _SimV2Bridge();
      final transport = _SimV2Transport();
      final trustStorage = _InMemorySecureStorage();
      final trust = E2eeKeyTrustService.forTesting(secureStorage: trustStorage);
      final service = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: _InMemorySecureStorage(),
        keyTrustService: trust,
      );
      await service.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/v2_chg.redb');

      // Sesi awal dengan perangkat lama Bob (10, 11).
      await service.ensurePeerSession(peerUserId: 'peer-bob');
      final oldXFp = E2eeService.getPublicKeyFingerprint(
        base64Encode(transport.peerIdentity.x25519),
      );
      await trust.markVerified(
        ownerUserId: 'u-alice',
        peerUserId: 'peer-bob',
        currentFingerprint: oldXFp,
        namespace: KeyTrustNamespace.v2,
      );
      final initBefore = bridge.initOutboundCalls;

      // Bob instal ulang -> identitas baru (77, 78) di epoch 3 serial 1.
      final newId = (
        x25519: List<int>.filled(32, 77),
        ed25519: List<int>.filled(32, 78),
      );
      transport.peerIdentity = newId;
      transport.bundleEpoch = 3;
      transport.bundleSerial = 1;
      final newXFp = E2eeService.getPublicKeyFingerprint(
        base64Encode(newId.x25519),
      );
      final newEdFp = E2eeService.getPublicKeyFingerprint(
        base64Encode(newId.ed25519),
      );

      final res = await service.acceptVerifiedPeerIdentityChange(
        'peer-bob',
        expectedX25519Fingerprint: newXFp,
        expectedEd25519Fingerprint: newEdFp,
        markAsVerified: true,
      );
      expect(res.status, VerifiedPeerAcceptStatus.resetChangedSession);
      expect(res.sessionWasReset, isTrue);
      expect(bridge.resetPeerSessionCalls, 1);
      // KRITIS: accept TIDAK boleh memanggil ensurePeerSession outbound!
      expect(bridge.initOutboundCalls, initBefore);
      expect(bridge.hasSession, isFalse);

      // PreKey masuk dari identitas baru langsung diterima dan membentuk sesi inbound!
      final pt = await service.decryptDirectEnvelope(
        messageId: 'm-prekey-new',
        peerUserId: 'peer-bob',
        peerX25519: newId.x25519,
        peerEd25519: newId.ed25519,
        envelopeJson: _v2EnvelopeJson(
          senderId: 'peer-bob',
          roomId: 'room-1',
          isPreKey: true,
          pqEpoch: 1,
        ),
        expectedRoomId: 'room-1',
        expectedSenderId: 'peer-bob',
      );
      expect(utf8.decode(pt), 'decrypted:m-prekey-new');
      expect(bridge.hasSession, isTrue);
    });

    test('accept_verified_changed_identity_normal_epoch2_is_permanent_resend',
        () async {
      final bridge = _SimV2Bridge();
      final transport = _SimV2Transport();
      final trustStorage = _InMemorySecureStorage();
      final trust = E2eeKeyTrustService.forTesting(secureStorage: trustStorage);
      final service = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: _InMemorySecureStorage(),
        keyTrustService: trust,
      )..protocolV2EnabledOverride = true;
      final coordinator = ProtocolV2DecryptionCoordinator(service: service);
      final repo = ChatRepository(SupabaseService())
        ..protocolV2ServiceOverrideForTest = service
        ..protocolV2CoordinatorOverrideForTest = coordinator
        ..saveLocalMessageOverrideForTest = (_) async {}
        ..loadLocalMessageOverrideForTest = (_) async => null;

      await service.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/v2_ep2.redb');
      await service.ensurePeerSession(peerUserId: 'peer-bob');

      // Bob ganti identitas -> reset tanpa ensurePeerSession.
      final newId = (
        x25519: List<int>.filled(32, 88),
        ed25519: List<int>.filled(32, 89),
      );
      transport.peerIdentity = newId;
      transport.bundleEpoch = 3;
      transport.bundleSerial = 1;
      await service.acceptVerifiedPeerIdentityChange('peer-bob');

      // Pesan Normal epoch 2 dari sesi lama Bob tiba pasca-reset -> permanen + kode sebab.
      final msg = _makeDirectMsg(
        id: 'm-old-ep2',
        roomId: 'room-1',
        senderId: 'peer-bob',
        content: _v2EnvelopeJson(
          senderId: 'peer-bob',
          roomId: 'room-1',
          isPreKey: false,
          pqEpoch: 2,
        ),
      );
      final res = await repo.decryptAndHandleDirectMessage(
        roomId: 'room-1',
        msg: msg,
        currentUserId: 'u-alice',
      );
      expect(res.isUndecryptable, isTrue);
      expect(res.isPermanentDecryptFailure, isTrue);
      expect(res.failureReason, DirectDecryptFailureReason.v2NormalOrOldEpoch);
    });

    test('verified_then_new_incoming_message_decrypts', () async {
      // Skenario lapangan lengkap (v1 DAN v2): sesudah verifikasi, pesan masuk BARU terbaca!
      // Bagian A: v1
      final x = X25519();
      final aliceKp = await x.newKeyPair();
      final bobOldKp = await x.newKeyPair();
      final bobNewKp = await x.newKeyPair();
      final alicePub = base64Encode((await aliceKp.extractPublicKey()).bytes);
      final bobOldPub = base64Encode((await bobOldKp.extractPublicKey()).bytes);
      final bobNewPub = base64Encode((await bobNewKp.extractPublicKey()).bytes);

      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.identityOverrideForTest = aliceKp;
      E2eeService.instance.resolvePeerIdOverrideForTest = (_, _) async => 'u-bob';
      var liveBobPub = bobOldPub;
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async => (
            found: true,
            publicKeyB64: liveBobPub,
          );
      // Warm cache Alice ke Bob lama.
      await E2eeService.instance.encryptForRoom('room-v1', 'pesan-lama');

      // Bob instal ulang dan mengirim pesan baru dengan kunci baru.
      liveBobPub = bobNewPub;
      E2eeService.instance.currentUserIdOverrideForTest = 'u-bob';
      E2eeService.instance.identityOverrideForTest = bobNewKp;
      E2eeService.instance.resolvePeerIdOverrideForTest = (_, _) async => 'u-alice';
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async => (
            found: true,
            publicKeyB64: alicePub,
          );
      final bobNewEnvelope = await E2eeService.instance.encryptForRoom(
        'room-v1',
        'halo baru sesudah verifikasi v1',
      );
      expect(bobNewEnvelope, isNotNull);

      // Alice memverifikasi Bob baru lalu menerima pesan masuk baru -> terbaca!
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.identityOverrideForTest = aliceKp;
      E2eeService.instance.resolvePeerIdOverrideForTest = (_, _) async => 'u-bob';
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async => (
            found: true,
            publicKeyB64: liveBobPub,
          );
      E2eeService.instance.invalidateRoomKey('room-v1');
      final v1Plain = await E2eeService.instance.decryptForRoomDetailed(
        'room-v1',
        bobNewEnvelope!,
      );
      expect(v1Plain.isUndecryptable, isFalse);
      expect(v1Plain.content, 'halo baru sesudah verifikasi v1');

      // Bagian B: v2
      final bridge = _SimV2Bridge();
      final transport = _SimV2Transport();
      final trust = E2eeKeyTrustService.forTesting(
        secureStorage: _InMemorySecureStorage(),
      );
      final v2 = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: _InMemorySecureStorage(),
        keyTrustService: trust,
      )..protocolV2EnabledOverride = true;
      final coord = ProtocolV2DecryptionCoordinator(service: v2);
      final repo = ChatRepository(SupabaseService())
        ..protocolV2ServiceOverrideForTest = v2
        ..protocolV2CoordinatorOverrideForTest = coord
        ..saveLocalMessageOverrideForTest = (_) async {}
        ..loadLocalMessageOverrideForTest = (_) async => null;

      await v2.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/v2_field.redb');
      await v2.ensurePeerSession(peerUserId: 'u-bob');
      final oldFp = E2eeService.getPublicKeyFingerprint(
        base64Encode(transport.peerIdentity.x25519),
      );
      await trust.markVerified(
        ownerUserId: 'u-alice',
        peerUserId: 'u-bob',
        currentFingerprint: oldFp,
        namespace: KeyTrustNamespace.v2,
      );

      final bobNewV2 = (
        x25519: List<int>.filled(32, 91),
        ed25519: List<int>.filled(32, 92),
      );
      transport.peerIdentity = bobNewV2;
      transport.bundleEpoch = 3;
      transport.bundleSerial = 1;
      final accept = await v2.acceptVerifiedPeerIdentityChange(
        'u-bob',
        expectedX25519Fingerprint: E2eeService.getPublicKeyFingerprint(
          base64Encode(bobNewV2.x25519),
        ),
        expectedEd25519Fingerprint: E2eeService.getPublicKeyFingerprint(
          base64Encode(bobNewV2.ed25519),
        ),
        markAsVerified: true,
        coordinator: coord,
      );
      expect(accept.isSuccess, isTrue);

      final incomingNewMsg = _makeDirectMsg(
        id: 'm-after-verify',
        roomId: 'room-v2',
        senderId: 'u-bob',
        content: _v2EnvelopeJson(
          senderId: 'u-bob',
          roomId: 'room-v2',
          isPreKey: true,
          pqEpoch: 1,
        ),
      );
      final v2Res = await repo.decryptAndHandleDirectMessage(
        roomId: 'room-v2',
        msg: incomingNewMsg,
        currentUserId: 'u-alice',
      );
      expect(v2Res.isUndecryptable, isFalse);
      expect(v2Res.content, 'decrypted:m-after-verify');
    });

    test('Matriks v1 cooldown tidak mengklasifikasi gagal MAC sebagai permanen & peer tanpa lawan ditolak',
        () async {
      final x = X25519();
      final aliceKp = await x.newKeyPair();
      final bobOldKp = await x.newKeyPair();
      final bobNewKp = await x.newKeyPair();
      final bobOldPub = base64Encode((await bobOldKp.extractPublicKey()).bytes);
      final bobNewPub = base64Encode((await bobNewKp.extractPublicKey()).bytes);

      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.identityOverrideForTest = aliceKp;
      E2eeService.instance.resolvePeerIdOverrideForTest = (_, _) async => 'u-bob';
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async => (
            found: true,
            publicKeyB64: bobOldPub,
          );
      await E2eeService.instance.encryptForRoom('room-cd', 'seed');

      // Envelope dibuat dengan kunci baru Bob, sedangkan Alice masih di cooldown cache kunci lama.
      E2eeService.instance.debugSetForceRefreshTimestamp(
        'room-cd',
        DateTime.now(),
      );
      E2eeService.instance.debugForceRefreshCooldownOverride = true;
      final fakeEnv = jsonEncode({
        'v': 1,
        'a': E2eeService.algorithmName,
        'ct': base64Encode(List<int>.filled(48, 3)),
      });
      final outcome = await E2eeService.instance.decryptForRoomDetailed(
        'room-cd',
        fakeEnv,
      );
      expect(outcome.isUndecryptable, isTrue);
      expect(outcome.isPermanentFailure, isFalse);
      expect(outcome.reason, DirectDecryptFailureReason.transient);

      // Room 1:1 tanpa lawan aktif (atau lawan sudah deleted_at) melempar error, bukan pakai kunci sendiri.
      E2eeService.instance.resetCacheForTest();
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.identityOverrideForTest = aliceKp;
      E2eeService.instance.listActiveRoomParticipantIdsOverrideForTest =
          (_, _) async => ['u-alice'];
      E2eeService.instance.roomTypeOverrideForTest = (_) async => 'normal';
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async => (
            found: true,
            publicKeyB64: bobNewPub,
          );
      await expectLater(
        () => E2eeService.instance.encryptForRoom('room-orphan', 'halo'),
        throwsA(isA<E2eeUnavailableException>()),
      );
    });

    test('Matriks v2: PEER_IDENTITY_CHANGED sesudah ack terverifikasi tetap beku aksiabel & rollback bundle ditolak',
        () async {
      final bridge = _SimV2Bridge();
      final transport = _SimV2Transport();
      final trust = E2eeKeyTrustService.forTesting(
        secureStorage: _InMemorySecureStorage(),
      );
      final v2 = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: _InMemorySecureStorage(),
        keyTrustService: trust,
      )..protocolV2EnabledOverride = true;
      await v2.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/v2_ack.redb');
      await v2.ensurePeerSession(peerUserId: 'peer-bob');

      final oldFp = E2eeService.getPublicKeyFingerprint(
        base64Encode(transport.peerIdentity.x25519),
      );
      await trust.markVerified(
        ownerUserId: 'u-alice',
        peerUserId: 'peer-bob',
        currentFingerprint: oldFp,
        namespace: KeyTrustNamespace.v2,
      );
      // Simulasi user pernah dismiss banner tanpa reset sesi.
      final newId = (
        x25519: List<int>.filled(32, 66),
        ed25519: List<int>.filled(32, 67),
      );
      final newFp = E2eeService.getPublicKeyFingerprint(
        base64Encode(newId.x25519),
      );
      await trust.acknowledgeKeyChange(
        ownerUserId: 'u-alice',
        peerUserId: 'peer-bob',
        currentFingerprint: newFp,
        namespace: KeyTrustNamespace.v2,
      );

      // Pesan masuk dari identitas baru tetap wajib membekukan peer (bukan transien diam).
      await expectLater(
        () => v2.decryptDirectEnvelope(
          messageId: 'm-after-ack',
          peerUserId: 'peer-bob',
          peerX25519: newId.x25519,
          peerEd25519: newId.ed25519,
          envelopeJson: _v2EnvelopeJson(
            senderId: 'peer-bob',
            roomId: 'room-1',
            isPreKey: true,
          ),
          expectedRoomId: 'room-1',
          expectedSenderId: 'peer-bob',
        ),
        throwsA(
          predicate((e) => e.toString().contains('PEER_IDENTITY_CHANGED')),
        ),
      );
      expect(v2.isPeerFrozen('peer-bob'), isTrue);

      // Bundle klaim identitas ke-3 yang tidak cocok dengan fingerprint diakui -> freeze!
      transport.claimIdentityOverride = (
        x25519: List<int>.filled(32, 123),
        ed25519: List<int>.filled(32, 124),
      );
      transport.claimEpochOverride = 3;
      transport.claimSerialOverride = 1;
      await expectLater(
        () => v2.ensurePeerSession(
          peerUserId: 'peer-bob',
          forceAcceptVerifiedChange: true,
        ),
        throwsA(isA<ProtocolV2IdentityFreezeException>()),
      );

      // Bundle klaim cocok fingerprint diakui tetapi rollback epoch -> BUNDLE_ROLLBACK_REJECTED.
      transport.claimIdentityOverride = newId;
      transport.claimEpochOverride = 1;
      transport.claimSerialOverride = 1;
      await expectLater(
        () => v2.ensurePeerSession(
          peerUserId: 'peer-bob',
          forceAcceptVerifiedChange: true,
        ),
        throwsA(
          predicate((e) => e.toString().contains('BUNDLE_ROLLBACK_REJECTED')),
        ),
      );
    });

    test('Interleaving 1: invalidasi saat _roomKey in-flight tidak menimpa generasi baru',
        () async {
      final x = X25519();
      final aliceKp = await x.newKeyPair();
      final bobOldKp = await x.newKeyPair();
      final bobNewKp = await x.newKeyPair();
      final bobOldPub = base64Encode((await bobOldKp.extractPublicKey()).bytes);
      final bobNewPub = base64Encode((await bobNewKp.extractPublicKey()).bytes);

      final firstFetchCompleter = Completer<({bool found, String? publicKeyB64})>();
      var fetchCount = 0;

      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.identityOverrideForTest = aliceKp;
      E2eeService.instance.resolvePeerIdOverrideForTest = (_, _) async => 'u-bob';
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async {
        fetchCount++;
        if (fetchCount == 1) return firstFetchCompleter.future;
        return (found: true, publicKeyB64: bobNewPub);
      };

      final f1 = E2eeService.instance.decryptForRoomDetailed(
        'room-race',
        jsonEncode({
          'v': 1,
          'a': E2eeService.algorithmName,
          'ct': base64Encode(List<int>.filled(48, 1)),
        }),
      );
      // Tunggu sampai fetch pertama benar-benar in-flight.
      await Future<void>.delayed(const Duration(milliseconds: 10));
      E2eeService.instance.invalidateRoomKey('room-race');

      // Permintaan generasi baru TIDAK boleh ikut menumpang future lama.
      final f2 = E2eeService.instance.encryptForRoom('room-race', 'baru');
      firstFetchCompleter.complete((found: true, publicKeyB64: bobOldPub));
      await Future.wait([f1, f2]);

      expect(fetchCount, 2);
      expect(
        E2eeService.instance.debugCachedPeerFingerprint('room-race'),
        E2eeService.getPublicKeyFingerprint(bobNewPub),
      );
    });

    test('Interleaving 2: dekripsi tiba di tengah acceptVerifiedPeerIdentityChange terserialisasi per peer',
        () async {
      final bridge = _SimV2Bridge();
      final transport = _SimV2Transport();
      final trust = E2eeKeyTrustService.forTesting(
        secureStorage: _InMemorySecureStorage(),
      );
      final v2 = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: _InMemorySecureStorage(),
        keyTrustService: trust,
      );
      final coord = ProtocolV2DecryptionCoordinator(service: v2);
      await v2.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/v2_ser.redb');
      await v2.ensurePeerSession(peerUserId: 'peer-bob');

      final newId = (
        x25519: List<int>.filled(32, 55),
        ed25519: List<int>.filled(32, 56),
      );
      transport.peerIdentity = newId;
      transport.bundleEpoch = 3;
      transport.bundleSerial = 1;

      final acceptFuture = v2.acceptVerifiedPeerIdentityChange(
        'peer-bob',
        coordinator: coord,
      );
      final decryptFuture = coord.decryptAndPersistDirect(
        messageId: 'm-after-reset',
        peerUserId: 'peer-bob',
        peerX25519: newId.x25519,
        peerEd25519: newId.ed25519,
        envelopeJson: _v2EnvelopeJson(
          senderId: 'peer-bob',
          roomId: 'room-1',
          isPreKey: true,
        ),
        expectedRoomId: 'room-1',
        expectedSenderId: 'peer-bob',
        persistLocal: (_) async {},
      );
      await Future.wait([acceptFuture, decryptFuture]);
      expect(bridge.events.indexOf('reset'), lessThan(bridge.events.indexOf('decrypt:m-after-reset')));
    });

    test('Interleaving 3: sync in-flight saat verifikasi selesai memicu replacement sync',
        () async {
      final repo = ChatRepository(SupabaseService());
      final ctrl = StreamController<List<Message>>.broadcast();
      addTearDown(ctrl.close);
      final syncStarted = Completer<void>();
      final releaseFirstSync = Completer<void>();
      var syncCalls = 0;

      repo.attachRoomPoolForTest(
        roomId: 'room-sync',
        controller: ctrl,
        pool: {},
        peerUserId: 'peer-bob',
        syncCallback: ({bool forceResubscribe = false}) async {
          syncCalls++;
          if (syncCalls == 1) {
            if (!syncStarted.isCompleted) syncStarted.complete();
            await releaseFirstSync.future;
          }
        },
      );

      final firstSync = repo.syncRoomMessagesNow('room-sync');
      await syncStarted.future;

      final retrySync = repo.invalidateDirectRoomKeyAndRetry(
        roomId: 'room-sync',
        peerUserId: 'peer-bob',
        refreshV2: false,
      );
      releaseFirstSync.complete();
      await Future.wait([firstSync, retrySync]);

      expect(syncCalls, 2);
    });

    test('Interleaving 4: batch [Normal, PreKey] urutan terbalik sembuh via post-batch retry 1x',
        () async {
      final repo = ChatRepository(SupabaseService());
      var sessionReady = false;
      var attemptsNormal = 0;

      final normalMsg = _makeDirectMsg(
        id: 'm-normal',
        roomId: 'room-b',
        senderId: 'peer-bob',
        content: _v2EnvelopeJson(
          senderId: 'peer-bob',
          roomId: 'room-b',
          isPreKey: false,
        ),
      );
      final preKeyMsg = _makeDirectMsg(
        id: 'm-prekey',
        roomId: 'room-b',
        senderId: 'peer-bob',
        content: _v2EnvelopeJson(
          senderId: 'peer-bob',
          roomId: 'room-b',
          isPreKey: true,
        ),
      );

      final out = await repo.decryptDirectBatchWithPostRetryForTest(
        roomId: 'room-b',
        messages: [normalMsg, preKeyMsg],
        currentUserId: 'u-alice',
        processSingle: (m) async {
          if (m.id == 'm-prekey') {
            sessionReady = true;
            return m.copyWith(content: 'prekey ok');
          }
          attemptsNormal++;
          if (!sessionReady) {
            return m.copyWith(content: E2eeService.undecryptableSentinel);
          }
          return m.copyWith(content: 'normal ok sesudah prekey');
        },
      );
      expect(attemptsNormal, 2);
      expect(out[0]?.content, 'normal ok sesudah prekey');
      expect(out[1]?.content, 'prekey ok');
    });

    test('Interleaving 5: verifikasi dari Pengaturan Kontak me-retry room non-aktif peer',
        () async {
      final repo = ChatRepository(SupabaseService());
      repo.registerDirectRoomForPeer('peer-bob', 'room-normal-inactive');
      repo.registerDirectRoomForPeer('peer-bob', 'room-guardian-inactive');
      final retried = <String>[];
      repo.retryNonActiveRoomOverrideForTest = (roomId, peerId) async {
        retried.add('$peerId:$roomId');
      };

      await repo.invalidateDirectRoomKeyAndRetry(
        peerUserId: 'peer-bob',
        refreshV2: false,
      );
      expect(
        retried.toSet(),
        equals({
          'peer-bob:room-normal-inactive',
          'peer-bob:room-guardian-inactive',
        }),
      );
    });

    test('Kriteria mesin struktural: no ensurePeerSession inside accept, single reset path, publish .select(), flag false',
        () {
      final v2Src = File('lib/data/services/protocol_v2_service.dart')
          .readAsStringSync();
      final acceptStart =
          v2Src.indexOf('acceptVerifiedPeerIdentityChange(');
      final acceptEnd = v2Src.indexOf('void syncPeerIdentityFreezeState(');
      expect(acceptStart, greaterThan(0));
      expect(acceptEnd, greaterThan(acceptStart));
      final acceptBody = v2Src.substring(acceptStart, acceptEnd);
      expect(acceptBody, isNot(contains('ensurePeerSession(')));

      // Hanya satu pemanggilan _bridge.resetPeerSession di seluruh ProtocolV2Service.
      expect(
        RegExp(r'_bridge\.resetPeerSession\(').allMatches(v2Src).length,
        1,
      );

      // Flag ENABLE_PROTOCOL_V2 tetap default false.
      expect(
        v2Src,
        contains("bool.fromEnvironment(\n  'ENABLE_PROTOCOL_V2',\n  defaultValue: false,"),
      );

      // Publish public key memakai .select() terverifikasi.
      final e2eeSrc =
          File('lib/data/services/e2ee_service.dart').readAsStringSync();
      expect(e2eeSrc, contains('.select(selectColumns)'));
      expect(e2eeSrc, contains("updated['e2ee_public_key'] == pubB64"));
      // Setiap .from('profiles').update( di e2ee_service.dart WAJIB diikuti .select( sebelum .maybeSingle().
      final profileUpdates = RegExp(
        r"\.from\('profiles'\)\s*\.update\([\s\S]{0,220}?\);",
      ).allMatches(e2eeSrc);
      expect(profileUpdates, isNotEmpty);
      for (final m in profileUpdates) {
        expect(
          m.group(0),
          contains('.select('),
          reason: 'Update profiles tanpa .select() verifikasi: ${m.group(0)}',
        );
      }
    });
  });
}
