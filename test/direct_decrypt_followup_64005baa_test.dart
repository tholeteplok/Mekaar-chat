import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/utils/group_resend_marker_resolver.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_decryption_coordinator.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/screens/new_device_onboarding_screen.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/auth/services/session_reset_service.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/e2ee_security_chip.dart';
import 'package:mekaar_chat/features/chat/widgets/safety_number_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;

class _MemStorage extends FlutterSecureStorage {
  _MemStorage({
    this.failReadKeys = const {},
  });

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
      throw StateError('read_error:$key');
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
  bool failReset = false;
  bool hasSession = false;
  int resetCalls = 0;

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
      '{}';

  @override
  Future<String> refillPrekeysJson({
    required BigInt handleId,
    required String deviceId,
    required int targetCount,
  }) async =>
      '{}';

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
    resetCalls++;
    if (failReset) throw StateError('simulated_reset_failure');
    final prev = hasSession;
    hasSession = false;
    return prev;
  }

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
  }) async {
    hasSession = true;
    return false;
  }

  @override
  Future<String> encryptMessageJson({
    required BigInt handleId,
    required String peerUserId,
    required String roomId,
    required List<int> plaintext,
  }) async =>
      '{"header":{"v":2},"ciphertext":[1]}';

  @override
  Future<List<int>> decryptEnvelopeJson({
    required BigInt handleId,
    required String messageId,
    required String peerUserId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
    required String envelopeJson,
  }) async {
    throw StateError('Dekripsi Olm gagal: normal_epoch2');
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
    final map = jsonDecode(bundleJson) as Map<String, dynamic>;
    final ep = (map['device_epoch'] as num).toInt();
    final ser = (map['serial'] as num).toInt();
    if (ep < minExpectedEpoch ||
        (ep == minExpectedEpoch && ser < minExpectedSerial)) {
      throw StateError('BUNDLE_ROLLBACK_REJECTED');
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
      List<int>.filled(64, 1);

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
  int epoch = 2;
  int serial = 2;
  bool strictReturnsNotFound = false;

  Map<String, dynamic> _row(String uid) => {
        'profile_id': uid,
        'device_id': 'dev-peer',
        'device_epoch': epoch,
        'bundle_version': 2,
        'bundle_serial': serial,
        'identity_x25519': base64Encode(peerIdentity.x25519),
        'identity_ed25519': base64Encode(peerIdentity.ed25519),
        'pq_pk': base64Encode(List<int>.filled(1184, 3)),
        'bundle_signature': base64Encode(List<int>.filled(64, 4)),
      };

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async =>
      {'olm_otk_count': 10, 'bundle_serial': 1};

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
  Future<Map<String, dynamic>> claimPrekeyBundle(String targetProfileId) async => {
        ..._row(targetProfileId),
        'olm_otk': {
          'key_id': 'otk-peer-1',
          'public_key': base64Encode(List<int>.filled(32, 20)),
          'signature': base64Encode(List<int>.filled(64, 21)),
        },
      };

  @override
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String targetProfileId,
  ) async =>
      peerIdentity;

  @override
  Future<Map<String, dynamic>?> fetchPeerSignedIdentityBundle(
    String targetProfileId,
  ) async =>
      _row(targetProfileId);

  @override
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  ) async {
    if (strictReturnsNotFound) {
      return const PeerBundleLookupResult(
        status: PeerBundleLookupStatus.notFound,
      );
    }
    return PeerBundleLookupResult(
      status: PeerBundleLookupStatus.found,
      row: _row(targetProfileId),
    );
  }

  @override
  Future<bool> hasPeerBundle(String targetProfileId) async => true;

  @override
  Future<bool> upgradeRoomEncryptionV2(String roomId) async => true;
}

Message _msg({
  required String id,
  required String roomId,
  required String senderId,
  required String content,
  MessageType type = MessageType.text,
  String? replyToId,
  bool isEncrypted = true,
  int encryptionVersion = 0,
  bool isControlEvent = false,
  bool isPermanentDecryptFailure = false,
  bool isViewOnce = false,
  DateTime? createdAt,
}) {
  final ts = createdAt ?? DateTime.parse('2026-12-31T10:00:00Z');
  return Message(
    id: id,
    roomId: roomId,
    senderId: senderId,
    content: content,
    type: type,
    replyToId: replyToId,
    isEncrypted: isEncrypted,
    encryptionVersion: encryptionVersion,
    isControlEvent: isControlEvent,
    isPermanentDecryptFailure: isPermanentDecryptFailure,
    isViewOnce: isViewOnce,
    createdAt: ts,
    updatedAt: ts,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    E2eeService.instance.resetCacheForTest();
    GroupE2eeService.instance.resetForTest();
    DirectDecryptDiagnosticsLog.clearForTest();
  });

  tearDown(() {
    E2eeService.instance.resetCacheForTest();
    GroupE2eeService.instance.resetForTest();
    DirectDecryptDiagnosticsLog.clearForTest();
  });

  group('Brief perbaikan dekripsi 1:1 lanjutan (basis 64005baa)', () {
    test('perangkat_lama_proses_hidup_mendeteksi_konflik_saat_resume', () async {
      final storage = _MemStorage();
      final x = X25519();
      final oldKp = await x.newKeyPair();
      final newKp = await x.newKeyPair();
      final oldPriv = await oldKp.extractPrivateKeyBytes();
      final oldPub = base64Encode((await oldKp.extractPublicKey()).bytes);
      final newPub = base64Encode((await newKp.extractPublicKey()).bytes);
      storage.data['e2ee_identity_private_v1_u-alice'] = base64Encode(oldPriv);

      var serverPub = oldPub;
      E2eeService.instance.secureStorageOverrideForTest = storage;
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.skipCleanSlateCheckForTest = true;
      E2eeService.instance.getEd25519PublicKeyB64OverrideForTest = () async => null;
      E2eeService.instance.fetchOwnProfileRowOverrideForTest = (_) async => {
            'e2ee_public_key': serverPub,
            'ed25519_identity_key': null,
          };

      await E2eeService.instance.ensureIdentity();
      expect(E2eeService.instance.identityStatusNotifier.value.isSynced, isTrue);

      // Perangkat baru mempublikasikan kunci baru sementara proses lama tetap hidup.
      serverPub = newPub;
      final status = await E2eeService.instance.onForegroundResumeOrConnectivity();
      expect(status.isConflict, isTrue);
      expect(
        status.localFingerprint,
        E2eeService.getPublicKeyFingerprint(oldPub),
      );
      expect(
        status.serverFingerprint,
        E2eeService.getPublicKeyFingerprint(newPub),
      );
    });

    test('perangkat_lama_proses_hidup_ditolak_kirim_sesudah_konflik', () async {
      final storage = _MemStorage();
      final x = X25519();
      final oldKp = await x.newKeyPair();
      final newKp = await x.newKeyPair();
      final oldPriv = await oldKp.extractPrivateKeyBytes();
      final oldPub = base64Encode((await oldKp.extractPublicKey()).bytes);
      final newPub = base64Encode((await newKp.extractPublicKey()).bytes);
      storage.data['e2ee_identity_private_v1_u-alice'] = base64Encode(oldPriv);

      var serverPub = oldPub;
      E2eeService.instance.secureStorageOverrideForTest = storage;
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.skipCleanSlateCheckForTest = true;
      E2eeService.instance.getEd25519PublicKeyB64OverrideForTest = () async => null;
      E2eeService.instance.fetchOwnProfileRowOverrideForTest = (_) async => {
            'e2ee_public_key': serverPub,
            'ed25519_identity_key': null,
          };

      await E2eeService.instance.ensureIdentity();
      serverPub = newPub;
      E2eeService.instance.markPostResumeIdentityCheckRequired();

      await expectLater(
        () => E2eeService.instance.encryptForRoom('room-1', 'halo rahasia'),
        throwsA(isA<E2eeIdentityConflictException>()),
      );
    });

    test('error_baca_secure_storage_tidak_memulai_clean_slate', () async {
      final storage = _MemStorage(
        failReadKeys: {'e2ee_identity_private_v1_u-alice'},
      );
      E2eeService.instance.secureStorageOverrideForTest = storage;

      final decision = await shouldShowNewDeviceOnboarding(
        authState: AuthState(
          user: const User(
            id: 'u-alice',
            appMetadata: {},
            userMetadata: {},
            aud: 'authenticated',
            createdAt: '2026-01-01',
          ),
          newDeviceLogin: true,
        ),
        e2ee: E2eeService.instance,
        groupE2ee: GroupE2eeService(secureStorage: storage),
      );
      expect(decision, NewDeviceOnboardingDecision.storageErrorBlocked);
      expect(
        NewDeviceCleanSlateService.instance.isOnboardingArmed('u-alice'),
        isFalse,
      );

      var markCalled = false;
      final res = await NewDeviceCleanSlateService.instance.execute(
        userId: 'u-alice',
        ports: NewDeviceCleanSlatePorts(
          checkLocalIdentityState: () =>
              E2eeService.instance.checkLocalIdentityState(userId: 'u-alice'),
          fetchAllRoomScopes: () async => const [
            ResetRoomScope(roomId: 'r-1', isGroup: false, otherUserId: 'u-bob'),
          ],
          fetchServerTimeStrict: () async => DateTime.utc(2026, 12, 31),
          markServerRoomReset: (_, _) async {
            markCalled = true;
            return RoomResetMarkerResult.cleared(DateTime.utc(2026, 12, 31));
          },
          deleteLocalRoomMessagesUpTo: (_, _) async {},
          clearLocalRoomCacheSummaryUpTo: (_, _) async {},
          deleteLocalRoomCallsUpTo: (_, _) async {},
          ensureIdentity: () async {},
        ),
      );
      expect(res.completed, isFalse);
      expect(markCalled, isFalse);
    });

    test('error_baca_ed25519_tidak_merotasi_atau_menimpa_server', () async {
      final storage = _MemStorage(
        failReadKeys: {'e2ee_ed25519_identity_seed_v1_u-alice'},
      );
      final groupE2ee = GroupE2eeService(secureStorage: storage);

      expect(
        await groupE2ee.checkLocalEd25519IdentityState(userId: 'u-alice'),
        LocalIdentityStorageState.error,
      );
      await expectLater(
        () => groupE2ee.getOrGenerateIdentityKeyPair(userId: 'u-alice'),
        throwsA(isA<E2eeStorageReadException>()),
      );
      expect(storage.writeCalls, 0);
    });

    test('resend_1on1_end_to_end_pengirim_asli_menyetujui', () {
      final t1 = DateTime.parse('2026-12-31T10:00:00Z');
      final t2 = DateTime.parse('2026-12-31T10:01:00Z');
      final t3 = DateTime.parse('2026-12-31T10:02:00Z');
      final origPlain = _msg(
        id: 'm1',
        roomId: 'dm-1',
        senderId: 'bob',
        content: 'isi asli',
        createdAt: t1,
      );
      final req = _msg(
        id: 'req-1',
        roomId: 'dm-1',
        senderId: 'alice',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'm1',
        isEncrypted: false,
        createdAt: t2,
      );
      final requesterMarkers = GroupResendMarkerResolver.resolve(
        messages: [
          origPlain.copyWith(content: E2eeService.undecryptableSentinel),
          req,
        ],
        currentUserId: 'alice',
        isGroup: false,
      );
      expect(requesterMarkers['m1']?.requestedByMe, isTrue);
      expect(requesterMarkers['m1']?.role, GroupResendMarkerRole.requesterPending);

      final senderMarkers = GroupResendMarkerResolver.resolve(
        messages: [origPlain, req],
        currentUserId: 'bob',
        isGroup: false,
      );
      expect(senderMarkers['m1']?.canApprove, isTrue);
      expect(senderMarkers['m1']?.role, GroupResendMarkerRole.senderActionable);

      final replacement = _msg(
        id: 'm1-resend',
        roomId: 'dm-1',
        senderId: 'bob',
        content: 'isi asli',
        replyToId: 'm1',
        createdAt: t3,
      );
      expect(
        GroupResendMarkerResolver.resolve(
          messages: [origPlain, req, replacement],
          currentUserId: 'bob',
          isGroup: false,
        ),
        isEmpty,
      );
    });

    test('kirim_saat_publish_pending_tidak_menciptakan_sentinel_permanen',
        () async {
      final storage = _MemStorage();
      E2eeService.instance.secureStorageOverrideForTest = storage;
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.skipCleanSlateCheckForTest = true;
      E2eeService.instance.getEd25519PublicKeyB64OverrideForTest = () async => null;
      E2eeService.instance.fetchOwnProfileRowOverrideForTest = (_) async => {
            'e2ee_public_key': null,
            'ed25519_identity_key': null,
          };
      E2eeService.instance.updateOwnProfileRowOverrideForTest =
          (_, _) async => null;

      await E2eeService.instance.ensureIdentity();
      expect(
        E2eeService.instance.identityStatusNotifier.value.isPublishPending,
        isTrue,
      );
      expect(E2eeRoomStatus.v1PublishPending.isE2ee, isFalse);

      await expectLater(
        () => E2eeService.instance.encryptForRoom('room-1', 'ditahan'),
        throwsA(isA<E2eePublishPendingException>()),
      );
    });

    test('invalidasi_membatalkan_derivasi_in_flight_dan_cooldown', () async {
      final x = X25519();
      final aliceKp = await x.newKeyPair();
      final bobOldKp = await x.newKeyPair();
      final bobNewKp = await x.newKeyPair();
      final bobOldPub = base64Encode((await bobOldKp.extractPublicKey()).bytes);
      final bobNewPub = base64Encode((await bobNewKp.extractPublicKey()).bytes);

      final firstFetch = Completer<({bool found, String? publicKeyB64})>();
      final fetchStarted = Completer<void>();
      var fetchCount = 0;

      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.identityOverrideForTest = aliceKp;
      E2eeService.instance.resolvePeerIdOverrideForTest = (_, _) async => 'u-bob';
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async {
        fetchCount++;
        if (fetchCount == 1) {
          if (!fetchStarted.isCompleted) fetchStarted.complete();
          return firstFetch.future;
        }
        return (found: true, publicKeyB64: bobNewPub);
      };

      final f1 = E2eeService.instance.encryptForRoom('room-inv', 'pertama');
      await fetchStarted.future;
      E2eeService.instance.invalidateRoomKeysForPeer('u-bob');
      firstFetch.complete((found: true, publicKeyB64: bobOldPub));
      await f1;

      expect(fetchCount, 2);
      expect(
        E2eeService.instance.debugCachedPeerFingerprint('room-inv'),
        E2eeService.getPublicKeyFingerprint(bobNewPub),
      );
    });

    test('verifikasi_v1_menolak_ed25519_tak_pernah_ditampilkan', () async {
      final x = X25519();
      final aliceKp = await x.newKeyPair();
      final alicePriv = await aliceKp.extractPrivateKeyBytes();
      final alicePub = base64Encode((await aliceKp.extractPublicKey()).bytes);
      final bobX = base64Encode(List<int>.filled(32, 9));
      final bobEd = base64Encode(List<int>.filled(32, 8));

      final storage = _MemStorage();
      storage.data['e2ee_identity_private_v1_u-alice'] = base64Encode(alicePriv);
      E2eeService.instance.secureStorageOverrideForTest = storage;
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.skipCleanSlateCheckForTest = true;
      E2eeService.instance.getEd25519PublicKeyB64OverrideForTest = () async => null;
      E2eeService.instance.fetchOwnProfileRowOverrideForTest = (_) async => {
            'e2ee_public_key': alicePub,
            'ed25519_identity_key': null,
          };
      E2eeService.instance.getPeerPublicKeysOverrideForTest = (_) async => (
            x25519PublicKey: bobX,
            ed25519IdentityKey: bobEd,
          );

      final trust = E2eeKeyTrustService.forTesting(secureStorage: _MemStorage());
      final res = await E2eeService.instance.verifyPeerDirectV1KeyStrict(
        ownerUserId: 'u-alice',
        peerUserId: 'u-bob',
        displayedX25519Fingerprint: E2eeService.getPublicKeyFingerprint(bobX),
        displayedEd25519Fingerprint: '',
        trustService: trust,
      );
      expect(res.verified, isFalse);
      expect(res.changedMidFlight, isTrue);
      expect(
        res.freshEd25519Fingerprint,
        E2eeService.getPublicKeyFingerprint(bobEd),
      );
    });

    test('klasifikasi_permanen_butuh_bukti_segar', () async {
      final storage = _MemStorage();
      final x = X25519();
      final aliceKp = await x.newKeyPair();
      final bobKp = await x.newKeyPair();
      final alicePriv = await aliceKp.extractPrivateKeyBytes();
      final bobPub = base64Encode((await bobKp.extractPublicKey()).bytes);
      storage.data['e2ee_identity_private_v1_u-alice'] = base64Encode(alicePriv);

      E2eeService.instance.secureStorageOverrideForTest = storage;
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.skipCleanSlateCheckForTest = true;
      E2eeService.instance.getEd25519PublicKeyB64OverrideForTest = () async => null;
      E2eeService.instance.resolvePeerIdOverrideForTest = (_, _) async => 'u-bob';
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async => (
            found: true,
            publicKeyB64: bobPub,
          );
      E2eeService.instance.fetchOwnProfileRowOverrideForTest =
          (_) async => throw StateError('network_down');

      final env = jsonEncode({
        'v': 1,
        'a': E2eeService.algorithmName,
        'ct': base64Encode(List<int>.filled(48, 5)),
      });
      final res = await E2eeService.instance.decryptForRoomDetailed('room-1', env);
      expect(res.isUndecryptable, isTrue);
      expect(res.isPermanentFailure, isFalse);
      expect(res.reason, DirectDecryptFailureReason.v1IdentityUnconfirmed);
    });

    test('accept_v2_error_reset_tidak_menyatakan_trust_diterima', () async {
      final bridge = _SimV2Bridge()..failReset = true;
      final transport = _SimV2Transport();
      final trustStorage = _MemStorage();
      final trust = E2eeKeyTrustService.forTesting(secureStorage: trustStorage);
      final v2 = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: _MemStorage(),
        keyTrustService: trust,
      );
      await v2.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/v2_rf.redb');
      await v2.ensurePeerSession(peerUserId: 'peer-bob');

      // Peer mengganti identitas sehingga reset sesi wajib dijalankan.
      transport.peerIdentity = (
        x25519: List<int>.filled(32, 77),
        ed25519: List<int>.filled(32, 78),
      );
      transport.epoch = 3;
      transport.serial = 1;

      final res = await v2.acceptVerifiedPeerIdentityChange(
        'peer-bob',
        markAsVerified: true,
      );
      expect(res.status, VerifiedPeerAcceptStatus.sessionResetFailedRefrozen);
      expect(res.isSuccess, isFalse);
      expect(v2.isPeerFrozen('peer-bob'), isTrue);
      final rec = await trust.readRecordStrict(
        ownerUserId: 'u-alice',
        peerUserId: 'peer-bob',
        namespace: KeyTrustNamespace.v2,
      );
      expect(rec?.isVerified ?? false, isFalse);
    });

    test('retry_v2_room_nonaktif_melewati_50_pesan', () async {
      final repo = ChatRepository(SupabaseService());
      final allMsgs = List<Message>.generate(
        65,
        (i) => _msg(
          id: 'm-$i',
          roomId: 'room-off',
          senderId: 'peer-bob',
          content: 'enc-$i',
          createdAt: DateTime.utc(2026, 12, 31, 10, i),
        ),
      );
      final batchesRequested = <int>[];
      repo.fetchNonActiveDirectEncryptedBatchOverrideForTest = (
        roomId, {
        DateTime? beforeCreatedAtUtc,
        int limit = 50,
      }) async {
        final eligible = allMsgs
            .where(
              (m) =>
                  beforeCreatedAtUtc == null ||
                  m.createdAt.toUtc().isBefore(beforeCreatedAtUtc),
            )
            .toList()
          ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
        final page = eligible.take(limit).toList();
        batchesRequested.add(page.length);
        return page;
      };
      final decryptedIds = <String>[];
      repo.decryptDirectOverrideForTest = (roomId, content) async {
        decryptedIds.add(content);
        return 'ok:$content';
      };
      repo.loadLocalMessageOverrideForTest = (_) async => null;
      repo.saveLocalMessageOverrideForTest = (_) async {};

      await repo.retryNonActiveDirectRoomSentinelsForTest(
        'room-off',
        'peer-bob',
        currentUserIdOverride: 'u-alice',
      );
      expect(batchesRequested, [50, 15]);
      expect(decryptedIds.length, 65);
    });

    test('kontrol_v2_permanen_tampil_aksiabel', () async {
      final bridge = _SimV2Bridge();
      final transport = _SimV2Transport();
      final trust = E2eeKeyTrustService.forTesting(secureStorage: _MemStorage());
      final v2 = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: _MemStorage(),
        keyTrustService: trust,
      )..protocolV2EnabledOverride = true;
      await v2.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/v2_ctrl.redb');

      final repo = ChatRepository(SupabaseService())
        ..protocolV2ServiceOverrideForTest = v2
        ..protocolV2CoordinatorOverrideForTest =
            ProtocolV2DecryptionCoordinator(service: v2)
        ..saveLocalMessageOverrideForTest = (_) async {}
        ..loadLocalMessageOverrideForTest = (_) async => null;
      var hideCalls = 0;
      repo.hideMessageOverrideForTest = (_, {String? roomId}) async {
        hideCalls++;
      };

      final env = jsonEncode({
        'header': {
          'v': 2,
          'sender_id': 'peer-bob',
          'room_id': 'room-c',
          'pq_epoch': 2,
          'olm_is_prekey': false,
        },
        'nonce': List<int>.filled(24, 1),
        'ciphertext': List<int>.filled(32, 2),
      });
      final ctrlMsg = _msg(
        id: 'ctrl-1',
        roomId: 'room-c',
        senderId: 'peer-bob',
        content: env,
        type: MessageType.system,
        encryptionVersion: 2,
        isControlEvent: true,
      );
      final res = await repo.decryptAndHandleDirectMessage(
        roomId: 'room-c',
        msg: ctrlMsg,
        currentUserId: 'u-alice',
      );
      expect(res.isUndecryptable, isTrue);
      expect(res.isPermanentDecryptFailure, isTrue);
      expect(res.failureReason, DirectDecryptFailureReason.v2NormalOrOldEpoch);
      expect(res.isControl, isFalse);
      expect(hideCalls, 0);
    });

    testWidgets('widget: ChatBubble kontrol v2 permanen menampilkan aksi Minta kirim ulang & menolak view-once',
        (tester) async {
      final ctrlPerm = _msg(
        id: 'ctrl-ui-1',
        roomId: 'room-c',
        senderId: 'bob',
        content: E2eeService.undecryptableSentinel,
        type: MessageType.system,
        encryptionVersion: 2,
        isControlEvent: true,
        isPermanentDecryptFailure: true,
      );
      final viewOncePerm = _msg(
        id: 'vo-1',
        roomId: 'room-c',
        senderId: 'bob',
        content: E2eeService.undecryptableSentinel,
        isViewOnce: true,
        isPermanentDecryptFailure: true,
      );
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  ChatBubble(
                    message: ctrlPerm,
                    isMe: false,
                    onRequestResend: (_) {},
                  ),
                  ChatBubble(
                    message: viewOncePerm,
                    isMe: false,
                    onRequestResend: (_) {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      expect(find.text('Pesan tidak dapat dibaca'), findsNWidgets(2));
      expect(find.text('Minta kirim ulang'), findsOneWidget);
    });

    testWidgets('widget: E2eeSecurityChip v1IdentityUnconfirmed & SafetyNumberSheet konflik',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  E2eeSecurityChip(
                    status: E2eeRoomStatus.v1IdentityUnconfirmed,
                    onRetry: () {},
                  ),
                  SafetyNumberSheet.buildOwnFingerprintComparisonCard(
                    context,
                    status: OwnIdentitySyncStatus.unconfirmed,
                    localFingerprint: 'AAAA BBBB',
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      expect(
        find.text('Status kunci perangkat belum terkonfirmasi'),
        findsOneWidget,
      );
      expect(find.text('Coba Lagi'), findsOneWidget);
    });

    test('Kriteria mesin struktural: tri-state onboarding, Ed25519 tanpa rotasi error, marker 1:1, v2 single reset, flag false',
        () {
      final listViewSrc = File(
        'lib/features/chat/widgets/chat_message_list_view.dart',
      ).readAsStringSync();
      expect(
        listViewSrc,
        isNot(contains('resendMarker: widget.isGroup ? resendMarkers[msg.id] : null')),
      );
      expect(listViewSrc, contains('resendMarker: resendMarkers[msg.id]'));

      final onboardingSrc = File(
        'lib/features/auth/screens/new_device_onboarding_screen.dart',
      ).readAsStringSync();
      expect(onboardingSrc, contains('checkLocalIdentityState'));
      expect(onboardingSrc, contains('LocalIdentityStorageState.error'));

      final groupE2eeSrc =
          File('lib/data/services/group_e2ee_service.dart').readAsStringSync();
      expect(groupE2eeSrc, contains('checkLocalEd25519IdentityState'));
      expect(groupE2eeSrc, contains('throw E2eeStorageReadException'));

      final v2Src =
          File('lib/data/services/protocol_v2_service.dart').readAsStringSync();
      final acceptStart = v2Src.indexOf('acceptVerifiedPeerIdentityChange(');
      final acceptEnd = v2Src.indexOf('void syncPeerIdentityFreezeState(');
      final acceptBody = v2Src.substring(acceptStart, acceptEnd);
      expect(acceptBody, isNot(contains('ensurePeerSession(')));
      expect(
        RegExp(r'_bridge\.resetPeerSession\(').allMatches(v2Src).length,
        1,
      );
      expect(
        v2Src,
        contains("bool.fromEnvironment(\n  'ENABLE_PROTOCOL_V2',\n  defaultValue: false,"),
      );
    });

    test('matriks: flag pending asing tidak force-publish & mendeteksi konflik',
        () async {
      final storage = _MemStorage();
      final x = X25519();
      final localKp = await x.newKeyPair();
      final serverKp = await x.newKeyPair();
      final localPriv = await localKp.extractPrivateKeyBytes();
      final serverPub = base64Encode((await serverKp.extractPublicKey()).bytes);
      storage.data['e2ee_identity_private_v1_u-alice'] = base64Encode(localPriv);
      storage.data['e2ee_pub_pending_v1_u-alice'] = 'foreign_stale_pub_b64';

      var updateCalls = 0;
      E2eeService.instance.secureStorageOverrideForTest = storage;
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.skipCleanSlateCheckForTest = true;
      E2eeService.instance.getEd25519PublicKeyB64OverrideForTest = () async => null;
      E2eeService.instance.fetchOwnProfileRowOverrideForTest = (_) async => {
            'e2ee_public_key': serverPub,
            'ed25519_identity_key': null,
          };
      E2eeService.instance.updateOwnProfileRowOverrideForTest = (uid, patch) async {
        updateCalls++;
        return {'id': uid, ...patch};
      };

      final st = await E2eeService.instance.reconcileOwnIdentityWithServer();
      expect(st.isConflict, isTrue);
      expect(updateCalls, 0);
    });

    test('matriks: v2 accept fallback notFound tetap melewati verifikasi bundle & anti-rollback',
        () async {
      final bridge = _SimV2Bridge();
      final transport = _SimV2Transport()..strictReturnsNotFound = true;
      final trust = E2eeKeyTrustService.forTesting(secureStorage: _MemStorage());
      final v2 = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: _MemStorage(),
        keyTrustService: trust,
      );
      await v2.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/v2_nf.redb');
      await trust.acceptPeerIdentityAndFloorStrict(
        ownerUserId: 'u-alice',
        peerUserId: 'peer-bob',
        currentFingerprint: E2eeService.getPublicKeyFingerprint(
          base64Encode(transport.peerIdentity.x25519),
        ),
        markAsVerified: true,
        bundleEpoch: 5,
        bundleSerial: 2,
      );

      // Bundle fallback dengan epoch lebih rendah (2 < 5) WAJIB ditolak.
      transport.epoch = 2;
      transport.serial = 1;
      final res = await v2.acceptVerifiedPeerIdentityChange(
        'peer-bob',
        markAsVerified: true,
      );
      expect(res.status, VerifiedPeerAcceptStatus.bundleVerificationFailedRefrozen);
      expect(res.isSuccess, isFalse);
      expect(v2.isPeerFrozen('peer-bob'), isTrue);
    });

    test('interleaving: permintaan kirim ulang kontrol v2 keluar dipenuhi sekali (idempoten)',
        () async {
      final repo = ChatRepository(SupabaseService());
      final resendCalls = <String>[];
      repo.loadOutboundControlResendMetaOverrideForTest = (id) async => id == 'ctrl-out-1'
          ? (
              controlMsgId: 'ctrl-out-1',
              roomId: 'room-1',
              kind: 'skdm',
              targetId: 'grp-1',
              payloadJson: null,
            )
          : null;
      repo.resendOutboundControlOverrideForTest = ({
        required String roomId,
        required String kind,
        required String targetId,
        String? payloadJson,
        required String requesterId,
      }) async {
        resendCalls.add('$roomId:$kind:$targetId:$requesterId');
      };

      final req1 = _msg(
        id: 'req-a',
        roomId: 'room-1',
        senderId: 'peer-bob',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'ctrl-out-1',
        isEncrypted: false,
      );
      final req2 = req1.copyWith(id: 'req-b');

      expect(
        await repo.handleIncomingResendRequestIfOutboundControl(
          roomId: 'room-1',
          requestMsg: req1,
          currentUserId: 'u-alice',
        ),
        isTrue,
      );
      expect(
        await repo.handleIncomingResendRequestIfOutboundControl(
          roomId: 'room-1',
          requestMsg: req2,
          currentUserId: 'u-alice',
        ),
        isTrue,
      );
      expect(resendCalls, ['room-1:skdm:grp-1:peer-bob']);
    });

    test('interleaving: error storage di tengah clean slate tetap fail-closed',
        () async {
      final res = await NewDeviceCleanSlateService.instance.execute(
        userId: 'u-alice',
        ports: NewDeviceCleanSlatePorts(
          checkLocalIdentityState: () async =>
              LocalIdentityStorageState.provenAbsent,
          fetchAllRoomScopes: () async => const [],
          fetchServerTimeStrict: () async => DateTime.utc(2026, 12, 31),
          markServerRoomReset: (_, _) async =>
              RoomResetMarkerResult.cleared(DateTime.utc(2026, 12, 31)),
          deleteLocalRoomMessagesUpTo: (_, _) async {},
          clearLocalRoomCacheSummaryUpTo: (_, _) async {},
          deleteLocalRoomCallsUpTo: (_, _) async {},
          ensureIdentity: () async {
            throw E2eeStorageReadException('simulated mid-onboarding error');
          },
        ),
      );
      expect(res.completed, isFalse);
      expect(res.errorMessage, isNotNull);
    });

    testWidgets('widget: status E2eeRoomStatus baru tidak pernah isE2ee',
        (tester) async {
      expect(E2eeRoomStatus.v1PublishPending.isE2ee, isFalse);
      expect(E2eeRoomStatus.v1IdentityConflict.isE2ee, isFalse);
      expect(E2eeRoomStatus.v1IdentityUnconfirmed.isE2ee, isFalse);
      expect(E2eeRoomStatus.v1StorageUnavailable.isE2ee, isFalse);
      expect(E2eeRoomStatus.ready.isE2ee, isTrue);
    });
  });
}
