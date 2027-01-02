import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/utils/group_resend_marker_resolver.dart';
import 'package:mekaar_chat/core/widgets/bubbles/group_resend_indicator.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/models/room_participant_preferences.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/block_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/data/services/protocol_v2_control_events.dart';
import 'package:mekaar_chat/data/services/protocol_v2_decryption_coordinator.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/screens/new_device_onboarding_screen.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/auth/services/session_reset_service.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:mekaar_chat/features/chat/screens/chat_screen.dart'
    show shouldBlockKeyBannerDismiss;
import 'package:mekaar_chat/features/chat/screens/contact_settings_screen.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_bottom_area.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_composer.dart';
import 'package:mekaar_chat/features/chat/widgets/e2ee_security_chip.dart';
import 'package:mekaar_chat/features/chat/widgets/safety_number_sheet.dart';
import 'package:mekaar_chat/features/settings/providers/block_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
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
  bool verifyRealEd25519Signature = false;
  int resetCalls = 0;
  Future<void> Function()? onBeforeDecrypt;

  static List<int> canonicalBundleSignInput(Map<String, dynamic> map) {
    final id = map['identity'] as Map<String, dynamic>;
    return utf8.encode(
      '${map['user_id']}|${map['device_id']}|${map['device_epoch']}|${map['serial']}|'
      '${base64Encode((id['x25519'] as List).cast<int>())}|'
      '${base64Encode((id['ed25519'] as List).cast<int>())}',
    );
  }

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
    if (onBeforeDecrypt != null) {
      await onBeforeDecrypt!();
    }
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
    final id = map['identity'] as Map<String, dynamic>;
    final xBytes = (id['x25519'] as List).cast<int>();
    final edBytes = (id['ed25519'] as List).cast<int>();
    if (verifyRealEd25519Signature) {
      final sigBytes = (map['signature'] as List).cast<int>();
      final ok = await Ed25519().verify(
        canonicalBundleSignInput(map),
        signature: Signature(
          sigBytes,
          publicKey: SimplePublicKey(edBytes, type: KeyPairType.ed25519),
        ),
      );
      if (!ok) {
        throw StateError('BUNDLE_SIGNATURE_INVALID');
      }
    }
    if (ep < minExpectedEpoch ||
        (ep == minExpectedEpoch && ser < minExpectedSerial)) {
      throw StateError('BUNDLE_ROLLBACK_REJECTED');
    }
    return V2VerifiedCallBundle(
      userId: expectedUserId,
      deviceId: map['device_id'] as String,
      deviceEpoch: ep,
      bundleSerial: ser,
      x25519: xBytes,
      ed25519: edBytes,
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
  List<int>? customBundleSignature;
  Future<void> Function()? onBeforeFetch;

  Map<String, dynamic> _row(String uid) => {
        'profile_id': uid,
        'device_id': 'dev-peer',
        'device_epoch': epoch,
        'bundle_version': 2,
        'bundle_serial': serial,
        'identity_x25519': base64Encode(peerIdentity.x25519),
        'identity_ed25519': base64Encode(peerIdentity.ed25519),
        'pq_pk': base64Encode(List<int>.filled(1184, 3)),
        'bundle_signature':
            base64Encode(customBundleSignature ?? List<int>.filled(64, 4)),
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

    test('verifikasi_v1_sidik_segar_kosong_bukan_changed_mid_flight',
        () async {
      final x = X25519();
      final aliceKp = await x.newKeyPair();
      final alicePriv = await aliceKp.extractPrivateKeyBytes();
      final alicePub = base64Encode((await aliceKp.extractPublicKey()).bytes);
      final bobX = base64Encode(List<int>.filled(32, 9));

      final storage = _MemStorage();
      storage.data['e2ee_identity_private_v1_u-alice'] =
          base64Encode(alicePriv);
      E2eeService.instance.secureStorageOverrideForTest = storage;
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.skipCleanSlateCheckForTest = true;
      E2eeService.instance.getEd25519PublicKeyB64OverrideForTest =
          () async => null;
      E2eeService.instance.fetchOwnProfileRowOverrideForTest = (_) async => {
            'e2ee_public_key': alicePub,
            'ed25519_identity_key': null,
          };
      // Kunci segar lawan tidak terambil (kosong).
      E2eeService.instance.getPeerPublicKeysOverrideForTest = (_) async => (
            x25519PublicKey: null,
            ed25519IdentityKey: null,
          );

      final trust =
          E2eeKeyTrustService.forTesting(secureStorage: _MemStorage());
      final res = await E2eeService.instance.verifyPeerDirectV1KeyStrict(
        ownerUserId: 'u-alice',
        peerUserId: 'u-bob',
        displayedX25519Fingerprint: E2eeService.getPublicKeyFingerprint(bobX),
        displayedEd25519Fingerprint: '',
        trustService: trust,
      );
      expect(res.verified, isFalse);
      expect(res.changedMidFlight, isFalse);
      expect(res.emptyFingerprint, isTrue);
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
      final sameTs = DateTime.utc(2026, 12, 31, 10, 0);
      final allMsgs = List<Message>.generate(
        75,
        (i) => _msg(
          id: 'm-${i.toString().padLeft(3, '0')}',
          roomId: 'room-off',
          senderId: 'peer-bob',
          content: 'enc-$i',
          // Sengaja gunakan created_at IDENTIK melintasi batas batch 50
          // untuk membuktikan keyset (created_at, id) tidak melewatkan satu pun pesan.
          createdAt: sameTs,
        ),
      );
      final batchesRequested = <int>[];
      repo.fetchNonActiveDirectEncryptedBatchOverrideForTest = (
        roomId, {
        DateTime? beforeCreatedAtUtc,
        String? beforeId,
        int limit = 50,
      }) async {
        final eligible = allMsgs.where((m) {
          if (beforeCreatedAtUtc == null || beforeId == null) return true;
          final ts = m.createdAt.toUtc();
          return ts.isBefore(beforeCreatedAtUtc) ||
              (ts.isAtSameMomentAs(beforeCreatedAtUtc) &&
                  m.id.compareTo(beforeId) < 0);
        }).toList()
          ..sort((a, b) {
            final cmp = b.createdAt.compareTo(a.createdAt);
            return cmp != 0 ? cmp : b.id.compareTo(a.id);
          });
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
      expect(batchesRequested, [50, 25]);
      expect(decryptedIds.length, 75);
      expect(decryptedIds.toSet().length, 75);
      expect(repo.pendingNonActiveDirectRetryRoomIds, isEmpty);
    });

    test('retry_nonaktif_error_tengah_menjadwalkan_ulang_dan_berhasil', () async {
      final repo = ChatRepository(SupabaseService());
      var failOnce = true;
      final decryptedIds = <String>[];
      repo.fetchNonActiveDirectEncryptedBatchOverrideForTest = (
        roomId, {
        DateTime? beforeCreatedAtUtc,
        String? beforeId,
        int limit = 50,
      }) async {
        if (failOnce) {
          failOnce = false;
          throw StateError('transient_network_drop');
        }
        return [
          _msg(
            id: 'm-rec-1',
            roomId: roomId,
            senderId: 'peer-bob',
            content: 'enc-rec-1',
            createdAt: DateTime.utc(2026, 12, 31, 10, 0),
          ),
        ];
      };
      repo.decryptDirectOverrideForTest = (roomId, content) async {
        decryptedIds.add(content);
        return 'pulih:$content';
      };
      repo.loadLocalMessageOverrideForTest = (_) async => null;
      repo.saveLocalMessageOverrideForTest = (_) async {};

      await repo.retryNonActiveDirectRoomSentinelsForTest(
        'room-retry',
        'peer-bob',
        currentUserIdOverride: 'u-alice',
      );
      expect(repo.pendingNonActiveDirectRetryRoomIds, contains('room-retry'));
      await repo.retryPendingNonActiveDirectRooms(
        currentUserIdOverride: 'u-alice',
      );
      expect(repo.pendingNonActiveDirectRetryRoomIds, isEmpty);
      expect(decryptedIds, ['enc-rec-1']);
    });

    test('kontrol_v2_permanen_disembunyikan_tanpa_bubble', () async {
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
      expect(res.isControl, isTrue);
      expect(hideCalls, 1);
    });

    testWidgets('widget: ChatBubble menekan kontrol v2 permanen, menampilkan aksi Minta kirim ulang pada pesan biasa, dan menolak view-once',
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
      final regularPerm = _msg(
        id: 'msg-ui-1',
        roomId: 'room-c',
        senderId: 'bob',
        content: E2eeService.undecryptableSentinel,
        type: MessageType.text,
        encryptionVersion: 2,
        isControlEvent: false,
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
                    message: regularPerm,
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

    test('interleaving: permintaan kirim ulang kontrol v2 keluar dipenuhi sekali (idempoten, konkuren, lintas restart) & memadamkan penanda peminta',
        () async {
      final requestStates =
          <String, ({String requestMsgId, String controlMsgId, String status, DateTime updatedAtUtc})>{};
      final resendCalls = <String>[];
      final sentReplies = <({String roomId, String replyToId, String text})>[];
      final gate = Completer<void>();

      ChatRepository makeRepo() {
        final r = ChatRepository(SupabaseService());
        addTearDown(r.clearOutboundControlResendMemoryState);
        r.areBothActiveGroupMembersOverrideForTest = ({
          required String groupId,
          required String currentUserId,
          required String peerUserId,
        }) async =>
            true;
        r.getOutboundControlResendRequestStateOverrideForTest =
            (reqId) async => requestStates[reqId];
        r.upsertOutboundControlResendRequestStateOverrideForTest = ({
          required String requestMsgId,
          required String controlMsgId,
          required String status,
        }) async {
          requestStates[requestMsgId] = (
            requestMsgId: requestMsgId,
            controlMsgId: controlMsgId,
            status: status,
            updatedAtUtc: DateTime.now().toUtc(),
          );
        };
        r.deleteOutboundControlResendRequestStateOverrideForTest =
            (reqId) async => requestStates.remove(reqId);
        r.hasOutboundReplySinceOverrideForTest = ({
          required String roomId,
          required String replyToId,
          required String senderId,
          required DateTime sinceUtc,
          String? expectedContent,
        }) async =>
            false;
        r.loadOutboundControlResendMetaOverrideForTest = (id) async =>
            id == 'ctrl-out-1'
                ? (
                    controlMsgId: 'ctrl-out-1',
                    roomId: 'room-1',
                    kind: 'skdm',
                    targetId: 'grp-1',
                    payloadJson: null,
                  )
                : null;
        r.resendOutboundControlOverrideForTest = ({
          required String roomId,
          required String kind,
          required String targetId,
          String? payloadJson,
          required String requesterId,
        }) async {
          await gate.future;
          resendCalls.add('$roomId:$kind:$targetId:$requesterId');
          return const SkdmDistributionReport(
            attempted: 1,
            succeeded: 1,
            failed: 0,
          );
        };
        r.sendOutboundControlResendReplyOverrideForTest = ({
          required String roomId,
          required String replyToId,
          required String text,
        }) async {
          sentReplies.add((roomId: roomId, replyToId: replyToId, text: text));
        };
        return r;
      }

      final repo = makeRepo();
      final req1 = _msg(
        id: 'req-a',
        roomId: 'room-1',
        senderId: 'peer-bob',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'ctrl-out-1',
        isEncrypted: false,
        createdAt: DateTime.utc(2026, 12, 31, 12, 0, 1),
      );

      // Dua pemanggilan konkuren untuk requestMsg.id yang sama -> single-flight.
      final f1 = repo.handleIncomingResendRequestIfOutboundControl(
        roomId: 'room-1',
        requestMsg: req1,
        currentUserId: 'u-alice',
      );
      final f2 = repo.handleIncomingResendRequestIfOutboundControl(
        roomId: 'room-1',
        requestMsg: req1,
        currentUserId: 'u-alice',
      );
      gate.complete();
      expect(await f1, isTrue);
      expect(await f2, isTrue);
      expect(resendCalls, ['room-1:skdm:grp-1:peer-bob']);
      expect(sentReplies.length, 1);
      expect(sentReplies.first.replyToId, 'ctrl-out-1');

      // Simulasi restart aplikasi untuk requestMsg.id yang sama -> tetap idempoten.
      final restartedRepo = makeRepo();
      expect(
        await restartedRepo.handleIncomingResendRequestIfOutboundControl(
          roomId: 'room-1',
          requestMsg: req1,
          currentUserId: 'u-alice',
        ),
        isTrue,
      );
      expect(resendCalls.length, 1);
      expect(sentReplies.length, 1);

      // Permintaan BARU (req-b) setelah balasan lama hilang/kedaluwarsa -> diproses ulang!
      final req2 = req1.copyWith(id: 'req-b');
      expect(
        await restartedRepo.handleIncomingResendRequestIfOutboundControl(
          roomId: 'room-1',
          requestMsg: req2,
          currentUserId: 'u-alice',
        ),
        isTrue,
      );
      expect(resendCalls.length, 2);
      expect(sentReplies.length, 2);

      // Di sisi peminta (Bob): sentinel kontrol permanen + request + balasan kutipan Alice
      // -> penanda padam & sentinel kontrol mati disembunyikan.
      final ctrlSentinel = _msg(
        id: 'ctrl-out-1',
        roomId: 'room-1',
        senderId: 'u-alice',
        content: E2eeService.undecryptableSentinel,
        type: MessageType.system,
        encryptionVersion: 2,
        isControlEvent: true,
        isPermanentDecryptFailure: true,
        createdAt: DateTime.utc(2026, 12, 31, 12, 0, 0),
      );
      final ackReply = _msg(
        id: 'reply-ack-1',
        roomId: 'room-1',
        senderId: 'u-alice',
        content: sentReplies.first.text,
        replyToId: sentReplies.first.replyToId,
        createdAt: DateTime.utc(2026, 12, 31, 12, 0, 2),
      );
      final resolvedBefore = GroupResendMarkerResolver.resolve(
        messages: [ctrlSentinel, req1],
        currentUserId: 'peer-bob',
        isGroup: false,
      );
      expect(resolvedBefore['ctrl-out-1']?.requestedByMe, isTrue);

      final resolvedAfter = GroupResendMarkerResolver.resolve(
        messages: [ctrlSentinel, req1, ackReply],
        currentUserId: 'peer-bob',
        isGroup: false,
      );
      expect(resolvedAfter['ctrl-out-1'], isNull);
      expect(
        GroupResendMarkerResolver.isFulfilledPermanentControlSentinel(
          message: ctrlSentinel,
          messages: [ctrlSentinel, req1, ackReply],
        ),
        isTrue,
      );
    });

    test('P0-1: kontrol v2 lama tanpa meta lokal tetap dipulihkan & memadamkan penanda peminta',
        () async {
      final requestStates =
          <String, ({String requestMsgId, String controlMsgId, String status, DateTime updatedAtUtc})>{};
      final recovered = <String>[];
      final sentReplies = <({String roomId, String replyToId, String text})>[];
      final repo = ChatRepository(SupabaseService());
      repo.getOutboundControlResendRequestStateOverrideForTest =
          (reqId) async => requestStates[reqId];
      repo.upsertOutboundControlResendRequestStateOverrideForTest = ({
        required String requestMsgId,
        required String controlMsgId,
        required String status,
      }) async {
        requestStates[requestMsgId] = (
          requestMsgId: requestMsgId,
          controlMsgId: controlMsgId,
          status: status,
          updatedAtUtc: DateTime.now().toUtc(),
        );
      };
      repo.deleteOutboundControlResendRequestStateOverrideForTest =
          (reqId) async => requestStates.remove(reqId);
      repo.hasOutboundReplySinceOverrideForTest = ({
        required String roomId,
        required String replyToId,
        required String senderId,
        required DateTime sinceUtc,
        String? expectedContent,
      }) async =>
          false;
      repo.loadOutboundControlResendMetaOverrideForTest = (_) async => null;
      repo.loadLocalMessageOverrideForTest = (_) async => null;
      repo.isOwnOutboundControlMessageOverrideForTest = ({
        required String roomId,
        required String controlMsgId,
        required String currentUserId,
      }) async =>
          controlMsgId == 'ctrl-old-pre-f01' && currentUserId == 'u-alice';
      repo.recoverSharedGroupSkdmForPeerOverrideForTest = ({
        required String requesterId,
        required String currentUserId,
      }) async {
        recovered.add('$currentUserId->$requesterId');
        return (
          sharedGroupCount: 1,
          report: const SkdmDistributionReport(
            attempted: 1,
            succeeded: 1,
            failed: 0,
          ),
        );
      };
      repo.sendOutboundControlResendReplyOverrideForTest = ({
        required String roomId,
        required String replyToId,
        required String text,
      }) async {
        sentReplies.add((roomId: roomId, replyToId: replyToId, text: text));
      };

      final req = _msg(
        id: 'req-old-1',
        roomId: 'room-1',
        senderId: 'peer-bob',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'ctrl-old-pre-f01',
        isEncrypted: false,
        createdAt: DateTime.utc(2026, 12, 31, 12, 0, 1),
      );
      final handled = await repo.handleIncomingResendRequestIfOutboundControl(
        roomId: 'room-1',
        requestMsg: req,
        currentUserId: 'u-alice',
      );
      expect(handled, isTrue);
      expect(recovered, ['u-alice->peer-bob']);
      expect(sentReplies.length, 1);
      expect(sentReplies.first.replyToId, 'ctrl-old-pre-f01');
      expect(
        sentReplies.first.text,
        GroupResendMarkerResolver.controlMetaMissingSkdmResyncedReplyText,
      );
      expect(requestStates['req-old-1']?.status, 'completed');

      final ctrlSentinel = _msg(
        id: 'ctrl-old-pre-f01',
        roomId: 'room-1',
        senderId: 'u-alice',
        content: E2eeService.undecryptableSentinel,
        type: MessageType.system,
        encryptionVersion: 2,
        isControlEvent: true,
        isPermanentDecryptFailure: true,
        createdAt: DateTime.utc(2026, 12, 31, 12, 0, 0),
      );
      final ackReply = _msg(
        id: 'reply-old-ack',
        roomId: 'room-1',
        senderId: 'u-alice',
        content: sentReplies.first.text,
        replyToId: sentReplies.first.replyToId,
        createdAt: DateTime.utc(2026, 12, 31, 12, 0, 2),
      );
      expect(
        GroupResendMarkerResolver.resolve(
          messages: [ctrlSentinel, req, ackReply],
          currentUserId: 'peer-bob',
          isGroup: false,
        ),
        isEmpty,
      );
      // Meta-absen jujur TIDAK menyembunyikan sentinel kontrol mati.
      expect(
        GroupResendMarkerResolver.isFulfilledPermanentControlSentinel(
          message: ctrlSentinel,
          messages: [ctrlSentinel, req, ackReply],
        ),
        isFalse,
      );
    });

    test('P1-1: inspectOwnIdentityFingerprints & resolveIdentityConflict tidak menimpa publishPending Ed25519 menjadi synced',
        () async {
      final storage = _MemStorage();
      final x = X25519();
      final localKp = await x.newKeyPair();
      final localPriv = await localKp.extractPrivateKeyBytes();
      final localPub = base64Encode((await localKp.extractPublicKey()).bytes);
      final edPub = base64Encode(List<int>.filled(32, 77));
      storage.data['e2ee_identity_private_v1_u-alice'] = base64Encode(localPriv);
      storage.data['e2ee_ed25519_pub_pending_v1_u-alice'] = edPub;

      E2eeService.instance.secureStorageOverrideForTest = storage;
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.skipCleanSlateCheckForTest = true;
      E2eeService.instance.getEd25519PublicKeyB64OverrideForTest =
          () async => edPub;
      E2eeService.instance.fetchOwnProfileRowOverrideForTest = (_) async => {
            'e2ee_public_key': localPub,
            'ed25519_identity_key': null,
          };
      E2eeService.instance.updateOwnProfileRowOverrideForTest = (uid, patch) async {
        // Simulasikan publish Ed25519 gagal (0 baris / tidak cocok).
        if (patch.containsKey('ed25519_identity_key')) return null;
        return {'id': uid, ...patch};
      };

      final inspected = await E2eeService.instance.inspectOwnIdentityFingerprints(
        refreshServer: true,
      );
      expect(inspected.status, OwnIdentitySyncStatus.publishPending);

      await E2eeService.instance.resolveIdentityConflictByPublishingThisDevice();
      expect(
        E2eeService.instance.identityStatusNotifier.value.status,
        OwnIdentitySyncStatus.publishPending,
      );
    });

    test('P1-2: pending clean-slate gagal-tertutup saat Ed25519 error di onboarding & execute',
        () async {
      SharedPreferences.setMockInitialValues({
        NewDeviceCleanSlateService.pendingKeyFor('u-alice'): jsonEncode({
          'reset_started_at': DateTime.utc(2026, 12, 31).toIso8601String(),
        }),
      });
      final storage = _MemStorage(
        failReadKeys: {'e2ee_ed25519_identity_seed_v1_u-alice'},
      );
      final xStorage = _MemStorage();
      E2eeService.instance.secureStorageOverrideForTest = xStorage;
      GroupE2eeService.instance.secureStorageOverrideForTest = storage;

      final decision = await shouldShowNewDeviceOnboarding(
        authState: AuthState(
          user: const User(
            id: 'u-alice',
            appMetadata: {},
            userMetadata: {},
            aud: 'authenticated',
            createdAt: '2026-12-31T00:00:00Z',
          ),
        ),
      );
      expect(decision, NewDeviceOnboardingDecision.storageErrorBlocked);

      NewDeviceCleanSlateService.instance.markOnboardingArmed('u-alice');
      final execRes = await NewDeviceCleanSlateService.instance.execute(
        userId: 'u-alice',
        ports: NewDeviceCleanSlatePorts(
          checkLocalIdentityState: () async =>
              LocalIdentityStorageState.provenAbsent,
          checkLocalEd25519IdentityState: () async =>
              LocalIdentityStorageState.error,
          fetchAllRoomScopes: () async => const [],
          fetchServerTimeStrict: () async => DateTime.utc(2026, 12, 31),
          markServerRoomReset: (_, _) async =>
              RoomResetMarkerResult.cleared(DateTime.utc(2026, 12, 31)),
          deleteLocalRoomMessagesUpTo: (_, _) async {},
          clearLocalRoomCacheSummaryUpTo: (_, _) async {},
          deleteLocalRoomCallsUpTo: (_, _) async {},
          ensureIdentity: () async {},
        ),
      );
      expect(execRes.completed, isFalse);
      expect(execRes.errorMessage, contains('Riwayat tidak dihapus'));
      expect(
        NewDeviceCleanSlateService.instance.isOnboardingArmed('u-alice'),
        isTrue,
      );
    });

    test('P1-3: markPostResumeIdentityCheckRequired saat reconcile pra-resume in-flight memaksa putaran baru',
        () async {
      final storage = _MemStorage();
      final x = X25519();
      final localKp = await x.newKeyPair();
      final otherKp = await x.newKeyPair();
      final localPriv = await localKp.extractPrivateKeyBytes();
      final localPub = base64Encode((await localKp.extractPublicKey()).bytes);
      final otherPub = base64Encode((await otherKp.extractPublicKey()).bytes);
      storage.data['e2ee_identity_private_v1_u-alice'] = base64Encode(localPriv);

      final firstFetchGate = Completer<void>();
      var fetchCalls = 0;
      E2eeService.instance.secureStorageOverrideForTest = storage;
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.skipCleanSlateCheckForTest = true;
      E2eeService.instance.getEd25519PublicKeyB64OverrideForTest = () async => null;
      E2eeService.instance.fetchOwnProfileRowOverrideForTest = (_) async => {
            'e2ee_public_key': localPub,
            'ed25519_identity_key': null,
          };
      await E2eeService.instance.ensureIdentity();
      E2eeService.instance.fetchOwnProfileRowOverrideForTest = (_) async {
        fetchCalls++;
        if (fetchCalls == 1) {
          await firstFetchGate.future;
          return {'e2ee_public_key': localPub, 'ed25519_identity_key': null};
        }
        return {'e2ee_public_key': otherPub, 'ed25519_identity_key': null};
      };

      final preResume = E2eeService.instance.reconcileOwnIdentityWithServer();
      await Future<void>.delayed(Duration.zero);
      // Resume terjadi saat putaran pertama masih in-flight.
      E2eeService.instance.markPostResumeIdentityCheckRequired();
      final postResume = E2eeService.instance.reconcileOwnIdentityWithServer(
        triggeredByResume: true,
      );
      firstFetchGate.complete();
      await preResume;
      final postStatus = await postResume;
      expect(fetchCalls, 2);
      expect(postStatus.isConflict, isTrue);
    });

    test('P1-10: matriks accept lengkap + ownerId kosong fail-closed + readRecordStrict fail-closed + tanda tangan Ed25519 nyata + re-entrant lock',
        () async {
      final ed = Ed25519();
      final edKp = await ed.newKeyPair();
      final edPub = (await edKp.extractPublicKey()).bytes;
      final xBytes = List<int>.filled(32, 10);

      Future<List<int>> signBundle(int epoch, int serial) async {
        final msg = _SimV2Bridge.canonicalBundleSignInput({
          'user_id': 'peer-bob',
          'device_id': 'dev-peer',
          'device_epoch': epoch,
          'serial': serial,
          'identity': {'x25519': xBytes, 'ed25519': edPub},
        });
        final sig = await ed.sign(msg, keyPair: edKp);
        return sig.bytes;
      }

      final bridge = _SimV2Bridge()..verifyRealEd25519Signature = true;
      final transport = _SimV2Transport()
        ..peerIdentity = (x25519: xBytes, ed25519: edPub)
        ..epoch = 3
        ..serial = 1
        ..customBundleSignature = await signBundle(3, 1);
      final trustStorage = _MemStorage();
      final trust = E2eeKeyTrustService.forTesting(secureStorage: trustStorage);
      final v2 = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: _MemStorage(),
        keyTrustService: trust,
      );

      // ownerId kosong -> fail-closed trustStorageFailedRefrozen
      final emptyOwnerRes = await v2.acceptVerifiedPeerIdentityChange('peer-bob');
      expect(
        emptyOwnerRes.status,
        VerifiedPeerAcceptStatus.trustStorageFailedRefrozen,
      );
      expect(v2.isPeerFrozen('peer-bob'), isTrue);

      await v2.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/v2_mat.redb');

      // Tanda tangan Ed25519 palsu -> bundleVerificationFailedRefrozen
      transport.customBundleSignature = List<int>.filled(64, 9);
      final badSigRes = await v2.acceptVerifiedPeerIdentityChange('peer-bob');
      expect(
        badSigRes.status,
        VerifiedPeerAcceptStatus.bundleVerificationFailedRefrozen,
      );
      expect(v2.isPeerFrozen('peer-bob'), isTrue);

      // Tanda tangan valid tapi mismatch fingerprint -> fingerprintMismatchRefrozen
      transport.customBundleSignature = await signBundle(3, 1);
      final mismatchRes = await v2.acceptVerifiedPeerIdentityChange(
        'peer-bob',
        expectedX25519Fingerprint: 'DEAD BEEF',
      );
      expect(
        mismatchRes.status,
        VerifiedPeerAcceptStatus.fingerprintMismatchRefrozen,
      );
      expect(v2.isPeerFrozen('peer-bob'), isTrue);

      // Tanda tangan valid & sesi gagal direset -> sessionResetFailedRefrozen
      bridge.failReset = true;
      final resetFailRes = await v2.acceptVerifiedPeerIdentityChange('peer-bob');
      expect(
        resetFailRes.status,
        VerifiedPeerAcceptStatus.sessionResetFailedRefrozen,
      );
      expect(v2.isPeerFrozen('peer-bob'), isTrue);
      bridge.failReset = false;

      // Tanda tangan valid -> sukses
      final preAcceptGen = v2.currentPeerFreezeGeneration('peer-bob');
      final okRes = await v2.acceptVerifiedPeerIdentityChange('peer-bob');
      expect(okRes.isSuccess, isTrue);
      expect(v2.isPeerFrozen('peer-bob'), isFalse);

      // Sinkronisasi freeze basi dengan expectedGeneration pra-accept TIDAK boleh
      // membekukan ulang peer setelah acceptVerifiedPeerIdentityChange berhasil.
      await v2.syncPeerIdentityFreezeStateSerialized(
        'peer-bob',
        const PeerKeyEvaluation(
          status: PeerKeyTrustStatus.changedFromVerified,
          currentFingerprint: 'OLD',
          previousFingerprint: 'PREV',
          shouldShowBanner: true,
        ),
        expectedGeneration: preAcceptGen,
      );
      expect(v2.isPeerFrozen('peer-bob'), isFalse);

      // Interleaving + Zone-reentrancy tanpa deadlock
      final order = <String>[];
      final coord = ProtocolV2DecryptionCoordinator(service: v2);
      await Future.wait([
        coord.runPeerSerialized(
          peerUserId: 'peer-bob',
          action: () async {
            order.add('a-start');
            await coord.runPeerSerialized(
              peerUserId: 'peer-bob',
              action: () async => order.add('a-nested'),
            );
            await Future<void>.delayed(const Duration(milliseconds: 10));
            order.add('a-end');
          },
        ),
        coord.runPeerSerialized(
          peerUserId: 'peer-bob',
          action: () async => order.add('b'),
        ),
      ]);
      expect(order, ['a-start', 'a-nested', 'a-end', 'b']);

      // Error baca trust store -> fail-closed di ensurePeerSession & decryptDirectEnvelope
      final brokenTrust = E2eeKeyTrustService.forTesting(
        secureStorage: _MemStorage(
          failReadKeys: {'e2ee_key_trust_v2_u-alice_peer-bob'},
        ),
      );
      final v2Broken = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: _MemStorage(),
        keyTrustService: brokenTrust,
      );
      await v2Broken.ensureInitialized(
        userId: 'u-alice',
        dbPath: '/tmp/v2_brk.redb',
      );
      await expectLater(
        () => v2Broken.ensurePeerSession(peerUserId: 'peer-bob'),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        () => v2Broken.decryptDirectEnvelope(
          messageId: 'msg-trust-err',
          peerUserId: 'peer-bob',
          peerX25519: xBytes,
          peerEd25519: edPub,
          envelopeJson: jsonEncode({
            'header': {
              'v': 2,
              'sender_id': 'peer-bob',
              'room_id': 'room-t',
              'pq_epoch': 1,
              'olm_is_prekey': false,
            },
            'nonce': List<int>.filled(24, 1),
            'ciphertext': List<int>.filled(32, 2),
          }),
          expectedRoomId: 'room-t',
          expectedSenderId: 'peer-bob',
        ),
        throwsA(isA<StateError>()),
      );
    });

    testWidgets('widget: E2eeRoomStatusNotifier grup E2EE menghormati status konflik/pending identitas sendiri',
        (tester) async {
      final prev = E2eeService.instance.identityStatusNotifier.value;
      addTearDown(() {
        E2eeService.instance.identityStatusNotifier.value = prev;
      });
      E2eeService.instance.identityStatusNotifier.value =
          const OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.conflictWithServer,
        localFingerprint: 'AAAA',
        serverFingerprint: 'BBBB',
      );
      final notifier = E2eeRoomStatusNotifier('grp-test-1');
      addTearDown(notifier.dispose);
      notifier.configureForRoom(isGroup: true, encryptionVersion: 1);
      expect(notifier.state, E2eeRoomStatus.v1IdentityConflict);

      E2eeService.instance.identityStatusNotifier.value =
          const OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.publishPending,
        localFingerprint: 'AAAA',
      );
      expect(notifier.state, E2eeRoomStatus.v1PublishPending);

      E2eeService.instance.identityStatusNotifier.value =
          const OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.synced,
        localFingerprint: 'AAAA',
        serverFingerprint: 'AAAA',
      );
      expect(notifier.state, E2eeRoomStatus.groupE2eeReady);
      await tester.pump(const Duration(milliseconds: 400));
    });

    testWidgets('widget: ContactSettingsScreen menampilkan tile konflik v1 & snackbar Coba Lagi saat inspeksi error',
        (tester) async {
      tester.view.physicalSize = const Size(430, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final prev = E2eeService.instance.identityStatusNotifier.value;
      addTearDown(() {
        E2eeService.instance.identityStatusNotifier.value = prev;
      });
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.skipCleanSlateCheckForTest = true;
      E2eeService.instance.getEd25519PublicKeyB64OverrideForTest = () async => null;
      final kp = await X25519().newKeyPair();
      final priv = await kp.extractPrivateKeyBytes();
      E2eeService.instance.secureStorageOverrideForTest = _MemStorage()
        ..data['e2ee_identity_private_v1_u-alice'] = base64Encode(priv);
      E2eeService.instance.fetchOwnProfileRowOverrideForTest =
          (_) async => throw StateError('network_down');
      E2eeService.instance.identityStatusNotifier.value =
          const OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.conflictWithServer,
        localFingerprint: 'AAAA BBBB',
        serverFingerprint: 'CCCC DDDD',
      );

      final fakeChatRepo = _FakeContactSettingsChatRepo();
      final fakeBlockRepo = _FakeBlockRepo();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith((_) => _FakeAuthNotifier()),
            chatRepositoryProvider.overrideWithValue(fakeChatRepo),
            blockRepositoryProvider.overrideWithValue(fakeBlockRepo),
            userContactsProvider.overrideWith(
              (ref) => _FakeContactsNotifier(ref),
            ),
            chatRoomsProvider.overrideWith(
              (ref) => _FakeChatRoomsNotifier(fakeChatRepo, ref),
            ),
            hiddenRoomIdsProvider.overrideWith(
              (_) => _FakeHiddenRoomIdsNotifier(),
            ),
            hiddenContactUserIdsProvider.overrideWith(
              (_) => _FakeHiddenContactUserIdsNotifier(),
            ),
          ],
          child: const MaterialApp(
            home: ContactSettingsScreen(
              roomId: 'room-cs-1',
              chatName: 'Bob',
              chatAvatar: 'B',
              otherUserId: 'peer-bob',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final conflictTile = find.byKey(
        const ValueKey('contact_settings_v1_conflict_tile'),
      );
      expect(conflictTile, findsOneWidget);
      await tester.ensureVisible(conflictTile);
      await tester.tap(conflictTile);
      await tester.pumpAndSettle();

      expect(find.text('Coba Lagi'), findsOneWidget);
    });

    testWidgets('widget: ChatBubble + GroupResendIndicator 1:1 stale normal vs ViewOnce',
        (tester) async {
      final staleNormal = _msg(
        id: 'st-1',
        roomId: 'room-1',
        senderId: 'peer-bob',
        content: GroupE2eeService.pendingKeySentinel,
        createdAt: DateTime.now().toUtc().subtract(const Duration(minutes: 10)),
      );
      final staleViewOnce = _msg(
        id: 'st-vo-1',
        roomId: 'room-1',
        senderId: 'peer-bob',
        content: GroupE2eeService.pendingKeySentinel,
        isViewOnce: true,
        createdAt: DateTime.now().toUtc().subtract(const Duration(minutes: 10)),
      );
      final req = _msg(
        id: 'req-ui-1',
        roomId: 'room-1',
        senderId: 'peer-bob',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'orig-1',
        isEncrypted: false,
      );
      final orig = _msg(
        id: 'orig-1',
        roomId: 'room-1',
        senderId: 'u-alice',
        content: 'Halo rahasia',
      );
      final senderMarkers = GroupResendMarkerResolver.resolve(
        messages: [orig, req],
        currentUserId: 'u-alice',
        isGroup: false,
      );
      var tappedResend = false;
      var tappedApprove = false;

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  ChatBubble(
                    message: staleNormal,
                    isMe: false,
                    onRequestResend: (_) => tappedResend = true,
                  ),
                  ChatBubble(
                    message: staleViewOnce,
                    isMe: false,
                    onRequestResend: (_) {},
                  ),
                  GroupResendIndicator(
                    state: senderMarkers['orig-1']!,
                    isMe: true,
                    onApproveResend: () => tappedApprove = true,
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      expect(find.text('Minta kirim ulang'), findsOneWidget);
      await tester.tap(find.text('Minta kirim ulang'));
      expect(tappedResend, isTrue);

      await tester.tap(find.text('Kirim ulang pesan'));
      expect(tappedApprove, isTrue);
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

    test('P1-4 & P1-5: invalidasi berulang pada encryptForRoom fail-closed dan pass-2 stale tidak pernah permanen',
        () async {
      final x = X25519();
      final localKp = await x.newKeyPair();
      final peerKp = await x.newKeyPair();
      final peerPub = base64Encode((await peerKp.extractPublicKey()).bytes);
      const roomId = 'room-inval-1';
      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.identityOverrideForTest = localKp;
      E2eeService.instance.resolvePeerIdOverrideForTest = (_, _) async => 'peer-x';
      E2eeService.instance.debugForceRefreshCooldownOverride = false;
      E2eeService.instance.invalidateRoomKey(roomId);
      // Seed cache agar Pass 1 gagal MAC dan memicu Pass 2.
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async {
        // Picu invalidasi tepat saat fetch agar hasil tidak pernah dianggap segar.
        E2eeService.instance.invalidateRoomKey(roomId);
        return (found: true, publicKeyB64: peerPub);
      };

      await expectLater(
        () => E2eeService.instance.encryptForRoom(roomId, 'rahasia'),
        throwsA(isA<E2eeUnavailableException>()),
      );

      // Reset override agar dapat menguji pass-2 non-fresh -> non-permanen.
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async =>
          (found: true, publicKeyB64: peerPub);
      final validEnv = await E2eeService.instance.encryptForRoom(roomId, 'halo');
      expect(validEnv, isNotNull);
      final parsed = jsonDecode(validEnv!) as Map<String, dynamic>;
      final ctBytes = base64Decode(parsed['ct'] as String);
      ctBytes[ctBytes.length - 1] ^= 0xFF;
      final badMacEnv = jsonEncode({
        'v': 1,
        'a': E2eeService.algorithmName,
        'ct': base64Encode(ctBytes),
      });

      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async {
        E2eeService.instance.invalidateRoomKey(roomId);
        return (found: true, publicKeyB64: peerPub);
      };
      final out = await E2eeService.instance.decryptForRoomDetailed(
        roomId,
        badMacEnv,
      );
      expect(out.isUndecryptable, isTrue);
      expect(out.isPermanentFailure, isFalse);
      expect(out.reason, DirectDecryptFailureReason.transient);
    });

    test('P1-4 concurrent waiters: dua encryptForRoom serentak saat invalidasi tengah jalan keduanya sukses tanpa null',
        () async {
      final x = X25519();
      final localKp = await x.newKeyPair();
      final peerKp = await x.newKeyPair();
      final peerPub = base64Encode((await peerKp.extractPublicKey()).bytes);
      const roomId = 'room-inval-conc';
      final firstFetchGate = Completer<void>();
      var fetchCalls = 0;

      E2eeService.instance.currentUserIdOverrideForTest = 'u-alice';
      E2eeService.instance.identityOverrideForTest = localKp;
      E2eeService.instance.resolvePeerIdOverrideForTest =
          (_, _) async => 'peer-conc';
      E2eeService.instance.debugForceRefreshCooldownOverride = false;
      E2eeService.instance.invalidateRoomKey(roomId);
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async {
        fetchCalls++;
        if (fetchCalls == 1) {
          await firstFetchGate.future;
          E2eeService.instance.invalidateRoomKey(roomId);
        }
        return (found: true, publicKeyB64: peerPub);
      };

      final f1 = E2eeService.instance.encryptForRoom(roomId, 'pesan-1');
      final f2 = E2eeService.instance.encryptForRoom(roomId, 'pesan-2');
      await Future<void>.delayed(Duration.zero);
      firstFetchGate.complete();

      final c1 = await f1;
      final c2 = await f2;
      expect(c1, isNotNull);
      expect(c2, isNotNull);
      expect(c1, contains('"v":1'));
      expect(c2, contains('"v":1'));
      expect(fetchCalls, greaterThanOrEqualTo(2));

      final chatScreenSrc = File(
        'lib/features/chat/screens/chat_screen.dart',
      ).readAsStringSync();
      final dismissStart = chatScreenSrc.indexOf(
        'Future<void> _dismissKeyChangedBanner()',
      );
      final dismissEnd = chatScreenSrc.indexOf(
        'Future<void> _dismissGroupKeyChangedBanner()',
      );
      final dismissBody = chatScreenSrc.substring(dismissStart, dismissEnd);
      expect(
        dismissBody,
        isNot(contains('acceptVerifiedPeerIdentityChange(')),
      );
      expect(chatScreenSrc, contains("child: const Text('Tinjau')"));
    });

    testWidgets('widget: status E2eeRoomStatus baru tidak pernah isE2ee',
        (tester) async {
      expect(E2eeRoomStatus.v1PublishPending.isE2ee, isFalse);
      expect(E2eeRoomStatus.v1IdentityConflict.isE2ee, isFalse);
      expect(E2eeRoomStatus.v1IdentityUnconfirmed.isE2ee, isFalse);
      expect(E2eeRoomStatus.v1StorageUnavailable.isE2ee, isFalse);
      expect(E2eeRoomStatus.ready.isE2ee, isTrue);
    });

    test('SQLite nyata: meta, state idempoten per-permintaan, hasOutboundReplyToMessageSince, & clearAll',
        () async {
      sqfliteFfiInit();
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute('''
        CREATE TABLE local_messages (
          id TEXT PRIMARY KEY,
          room_id TEXT NOT NULL,
          sender_id TEXT NOT NULL,
          content TEXT NOT NULL,
          media_url TEXT,
          msg_type TEXT NOT NULL,
          is_view_once INTEGER NOT NULL DEFAULT 0,
          is_opened INTEGER NOT NULL DEFAULT 0,
          opened_at TEXT,
          reply_to_id TEXT,
          is_deleted INTEGER NOT NULL DEFAULT 0,
          is_silent_deleted INTEGER NOT NULL DEFAULT 0,
          auto_delete_at TEXT,
          edited_at TEXT,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        )
      ''');
      final prevDb = LocalMessageDatabase.instance;
      prevDb.setDatabaseForTest(db, ftsAvailable: false);
      addTearDown(() async {
        prevDb.setDatabaseForTest(null);
        await db.close();
      });

      await prevDb.saveOutboundControlResendMeta(
        controlMsgId: 'ctrl-sql-1',
        roomId: 'room-sql',
        kind: 'skdm',
        targetId: 'grp-sql',
        payloadJson: 'must-be-dropped-for-skdm',
      );
      final meta = await prevDb.getOutboundControlResendMeta('ctrl-sql-1');
      expect(meta?.targetId, 'grp-sql');
      expect(meta?.payloadJson, isNull);

      await prevDb.upsertOutboundControlResendRequestState(
        requestMsgId: 'req-sql-1',
        controlMsgId: 'ctrl-sql-1',
        status: 'in_progress',
      );
      expect(
        (await prevDb.getOutboundControlResendRequestState('req-sql-1'))?.status,
        'in_progress',
      );
      await prevDb.upsertOutboundControlResendRequestState(
        requestMsgId: 'req-sql-1',
        controlMsgId: 'ctrl-sql-1',
        status: 'completed',
      );
      expect(
        (await prevDb.getOutboundControlResendRequestState('req-sql-1'))?.status,
        'completed',
      );

      final t0 = DateTime.utc(2026, 12, 31, 10, 0);
      await db.insert('local_messages', {
        'id': 'reply-sql-1',
        'room_id': 'room-sql',
        'sender_id': 'u-alice',
        'content': GroupResendMarkerResolver.controlSkdmResentReplyText,
        'msg_type': 'text',
        'reply_to_id': 'ctrl-sql-1',
        'is_deleted': 0,
        'is_silent_deleted': 0,
        'created_at': t0.add(const Duration(seconds: 5)).toIso8601String(),
        'updated_at': t0.add(const Duration(seconds: 5)).toIso8601String(),
      });
      expect(
        await prevDb.hasOutboundReplyToMessageSince(
          roomId: 'room-sql',
          replyToId: 'ctrl-sql-1',
          senderId: 'u-alice',
          sinceUtc: t0,
          expectedContent: GroupResendMarkerResolver.controlSkdmResentReplyText,
        ),
        isTrue,
      );
      expect(
        await prevDb.hasOutboundReplyToMessageSince(
          roomId: 'room-sql',
          replyToId: 'ctrl-sql-1',
          senderId: 'u-alice',
          sinceUtc: t0,
          expectedContent: 'balasan biasa berbeda',
        ),
        isFalse,
      );
      expect(
        await prevDb.hasOutboundReplyToMessageSince(
          roomId: 'room-sql',
          replyToId: 'ctrl-sql-1',
          senderId: 'u-alice',
          sinceUtc: t0.add(const Duration(seconds: 10)),
        ),
        isFalse,
      );

      await prevDb.markOutboundControlResendFulfilled('ctrl-sql-1');
      await prevDb.clearAll();
      expect(await prevDb.getOutboundControlResendMeta('ctrl-sql-1'), isNull);
      expect(
        await prevDb.getOutboundControlResendRequestState('req-sql-1'),
        isNull,
      );
      expect(
        await prevDb.hasFulfilledOutboundControlResend('ctrl-sql-1'),
        isFalse,
      );
    });

    test('691a4dfe P0-1/2/3: SKDM gagal non-terminal, DB tulis gagal 0 kirim, meta korup/0-grup jujur, dedup balasan, konkuren dapat false',
        () async {
      final skStore = InMemorySenderKeyStore();
      final gE2ee = GroupE2eeService(
        store: skStore,
        secureStorage: _MemStorage(),
      );
      final fakeRepo = _FakeSkdmChatRepo()..throwFrozen = true;
      final dist = GroupKeyDistributionService(
        groupE2eeService: gE2ee,
        chatRepository: fakeRepo,
        senderKeyStore: skStore,
        identityKeyResolver: (_) async => base64Encode(List<int>.filled(32, 9)),
        membershipVerifier: (_, _, _) async => true,
      );
      final frozenRep = await dist.distributeSenderKeyToGroupMembersDetailed(
        groupId: 'grp-real-1',
        currentUserId: 'u-alice',
        memberUserIds: const ['peer-bob'],
        forceResend: true,
      );
      expect(frozenRep.hasAnyFailure, isTrue);
      expect(frozenRep.frozenMemberIds, ['peer-bob']);
      expect(frozenRep.succeeded, 0);

      final states =
          <String, ({String requestMsgId, String controlMsgId, String status, DateTime updatedAtUtc})>{};
      final replies = <String>[];
      final failGate = Completer<void>();
      final repoFail = ChatRepository(SupabaseService());
      addTearDown(repoFail.clearOutboundControlResendMemoryState);
      repoFail.areBothActiveGroupMembersOverrideForTest = ({
        required String groupId,
        required String currentUserId,
        required String peerUserId,
      }) async =>
          true;
      repoFail.getOutboundControlResendRequestStateOverrideForTest =
          (id) async => states[id];
      repoFail.upsertOutboundControlResendRequestStateOverrideForTest = ({
        required String requestMsgId,
        required String controlMsgId,
        required String status,
      }) async {
        states[requestMsgId] = (
          requestMsgId: requestMsgId,
          controlMsgId: controlMsgId,
          status: status,
          updatedAtUtc: DateTime.now().toUtc(),
        );
      };
      repoFail.deleteOutboundControlResendRequestStateOverrideForTest =
          (id) async => states.remove(id);
      repoFail.hasOutboundReplySinceOverrideForTest = ({
        required String roomId,
        required String replyToId,
        required String senderId,
        required DateTime sinceUtc,
        String? expectedContent,
      }) async =>
          false;
      repoFail.loadOutboundControlResendMetaOverrideForTest = (id) async => (
            controlMsgId: id,
            roomId: 'r1',
            kind: 'skdm',
            targetId: 'grp-1',
            payloadJson: null,
          );
      repoFail.resendOutboundControlOverrideForTest = ({
        required String roomId,
        required String kind,
        required String targetId,
        String? payloadJson,
        required String requesterId,
      }) async {
        await failGate.future;
        return frozenRep;
      };
      repoFail.sendOutboundControlResendReplyOverrideForTest = ({
        required String roomId,
        required String replyToId,
        required String text,
      }) async {
        replies.add(text);
      };
      final reqFail = _msg(
        id: 'req-fail-1',
        roomId: 'r1',
        senderId: 'peer-bob',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'ctrl-1',
        isEncrypted: false,
      );
      final cf1 = repoFail.handleIncomingResendRequestIfOutboundControl(
        roomId: 'r1',
        requestMsg: reqFail,
        currentUserId: 'u-alice',
      );
      final cf2 = repoFail.handleIncomingResendRequestIfOutboundControl(
        roomId: 'r1',
        requestMsg: reqFail,
        currentUserId: 'u-alice',
      );
      failGate.complete();
      expect(await cf1, isFalse);
      expect(await cf2, isFalse);
      expect(replies, isEmpty);
      expect(states, isEmpty);

      var sendCalled = 0;
      repoFail.upsertOutboundControlResendRequestStateOverrideForTest = ({
        required String requestMsgId,
        required String controlMsgId,
        required String status,
      }) async {
        throw StateError('disk_full');
      };
      repoFail.resendOutboundControlOverrideForTest = ({
        required String roomId,
        required String kind,
        required String targetId,
        String? payloadJson,
        required String requesterId,
      }) async {
        sendCalled++;
        return const SkdmDistributionReport(
          attempted: 1,
          succeeded: 1,
          failed: 0,
        );
      };
      expect(
        await repoFail.handleIncomingResendRequestIfOutboundControl(
          roomId: 'r1',
          requestMsg: reqFail,
          currentUserId: 'u-alice',
        ),
        isFalse,
      );
      expect(sendCalled, 0);
      expect(replies, isEmpty);

      states.clear();
      repoFail.upsertOutboundControlResendRequestStateOverrideForTest = ({
        required String requestMsgId,
        required String controlMsgId,
        required String status,
      }) async {
        states[requestMsgId] = (
          requestMsgId: requestMsgId,
          controlMsgId: controlMsgId,
          status: status,
          updatedAtUtc: DateTime.now().toUtc(),
        );
      };
      repoFail.loadOutboundControlResendMetaOverrideForTest = (id) async => (
            controlMsgId: id,
            roomId: 'r1',
            kind: 'v2_append_only',
            targetId: 't1',
            payloadJson: '{corrupt-json',
          );
      repoFail.loadLocalMessageOverrideForTest = (_) async => null;
      repoFail.isOwnOutboundControlMessageOverrideForTest = ({
        required String roomId,
        required String controlMsgId,
        required String currentUserId,
      }) async =>
          true;
      repoFail.recoverSharedGroupSkdmForPeerOverrideForTest = ({
        required String requesterId,
        required String currentUserId,
      }) async =>
          (
            sharedGroupCount: 0,
            report: const SkdmDistributionReport(
              attempted: 0,
              succeeded: 0,
              failed: 0,
            ),
          );
      expect(
        await repoFail.handleIncomingResendRequestIfOutboundControl(
          roomId: 'r1',
          requestMsg: reqFail.copyWith(id: 'req-corrupt-1'),
          currentUserId: 'u-alice',
        ),
        isTrue,
      );
      expect(
        replies,
        [GroupResendMarkerResolver.controlMetaMissingUnavailableReplyText],
      );

      states['req-crash-1'] = (
        requestMsgId: 'req-crash-1',
        controlMsgId: 'ctrl-1',
        status: 'control_sent',
        updatedAtUtc: DateTime.now().toUtc(),
      );
      repoFail.hasOutboundReplySinceOverrideForTest = ({
        required String roomId,
        required String replyToId,
        required String senderId,
        required DateTime sinceUtc,
        String? expectedContent,
      }) async =>
          true;
      final beforeCount = replies.length;
      expect(
        await repoFail.handleIncomingResendRequestIfOutboundControl(
          roomId: 'r1',
          requestMsg: reqFail.copyWith(id: 'req-crash-1'),
          currentUserId: 'u-alice',
        ),
        isTrue,
      );
      expect(replies.length, beforeCount);
      expect(states['req-crash-1']?.status, 'completed');
    });

    test('691a4dfe P1: disappearing salinan terbatasi, owner kosong 3 jalur fail-closed, closeEngine naikkan generation, retry non-aktif hormati kunci layar',
        () async {
      final now = DateTime.utc(2026, 12, 31, 10, 0);
      final origExp = now.add(const Duration(minutes: 5));
      expect(
        resolveEffectiveAutoDeleteAt(
          nowUtc: now,
          autoDeleteHours: 24,
          maxAutoDeleteAtUtc: origExp,
        ),
        origExp,
      );
      expect(
        resolveEffectiveAutoDeleteAt(
          nowUtc: now,
          maxAutoDeleteAtUtc: origExp,
        ),
        origExp,
      );
      final expiredOrig = _msg(
        id: 'exp-1',
        roomId: 'r1',
        senderId: 'u-alice',
        content: 'sudah habis',
      ).copyWith(autoDeleteAt: now.subtract(const Duration(seconds: 1)));
      final reqExp = _msg(
        id: 'req-exp-1',
        roomId: 'r1',
        senderId: 'peer-bob',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'exp-1',
        isEncrypted: false,
      );
      final m = GroupResendMarkerResolver.resolve(
        messages: [expiredOrig, reqExp],
        currentUserId: 'u-alice',
        isGroup: false,
        now: now,
      );
      expect(m['exp-1']?.canApprove, isFalse);

      final v2 = ProtocolV2Service(
        bridge: _SimV2Bridge(),
        transport: _SimV2Transport(),
        secureStorage: _MemStorage(),
        keyTrustService: E2eeKeyTrustService.forTesting(
          secureStorage: _MemStorage(),
        ),
      );
      await v2.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/v2_gen.redb');
      final genBeforeClose = v2.currentPeerFreezeGeneration('peer-bob');
      await v2.closeSession();
      final genAfterClose = v2.currentPeerFreezeGeneration('peer-bob');
      expect(genAfterClose, greaterThan(genBeforeClose));
      expect(
        await v2.resetUnverifiedPeerSessionOnIdentityChange(
          peerUserId: 'peer-bob',
          newX25519: List<int>.filled(32, 1),
          newEd25519: List<int>.filled(32, 2),
        ),
        isFalse,
      );
      await expectLater(
        () => v2.decryptDirectEnvelope(
          messageId: 'm-no-owner',
          peerUserId: 'peer-bob',
          peerX25519: List<int>.filled(32, 1),
          peerEd25519: List<int>.filled(32, 2),
          envelopeJson: '{}',
          expectedRoomId: 'r1',
          expectedSenderId: 'peer-bob',
        ),
        throwsA(isA<StateError>()),
      );

      var fetchHits = 0;
      final repoLock = ChatRepository(SupabaseService())
        ..isAppLockedCheck = () => true;
      repoLock.fetchNonActiveDirectEncryptedBatchOverrideForTest = (
        roomId, {
        DateTime? beforeCreatedAtUtc,
        String? beforeId,
        int limit = 50,
      }) async {
        fetchHits++;
        return const [];
      };
      await repoLock.retryNonActiveDirectRoomSentinelsForTest(
        'r-locked',
        'peer-bob',
        currentUserIdOverride: 'u-alice',
      );
      expect(fetchHits, 0);
      expect(repoLock.pendingNonActiveDirectRetryRoomIds, contains('r-locked'));
      repoLock.clearOutboundControlResendMemoryState();
      expect(repoLock.pendingNonActiveDirectRetryRoomIds, isEmpty);

      final chatSrc = File(
        'lib/features/chat/screens/chat_screen.dart',
      ).readAsStringSync();
      expect(chatSrc, contains('frozenVerifiedPeersNotifier'));
      expect(chatSrc, contains('maxAutoDeleteAtUtc: originalMsg.autoDeleteAt'));
    });

    testWidgets('widget 691a4dfe: matriks grup v0/v>=1 blocker memblokir ChatBottomArea & retry(isGroup: true) pulih',
        (tester) async {
      final prev = E2eeService.instance.identityStatusNotifier.value;
      addTearDown(() {
        E2eeService.instance.identityStatusNotifier.value = prev;
      });

      final grpV0 = E2eeRoomStatusNotifier('grp-v0');
      addTearDown(grpV0.dispose);
      grpV0.configureForRoom(isGroup: true, encryptionVersion: 0);
      E2eeService.instance.identityStatusNotifier.value =
          const OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.conflictWithServer,
        localFingerprint: 'A',
        serverFingerprint: 'B',
      );
      expect(grpV0.state, E2eeRoomStatus.groupServerEncrypted);

      final grpV1 = E2eeRoomStatusNotifier('grp-v1');
      grpV1.configureForRoom(isGroup: true, encryptionVersion: 1);
      expect(grpV1.state, E2eeRoomStatus.v1IdentityConflict);

      final ctrl = TextEditingController();
      final focus = FocusNode();
      addTearDown(ctrl.dispose);
      addTearDown(focus.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            e2eeRoomStatusProvider('grp-v1').overrideWith((_) => grpV1),
            typingStateProvider('grp-v1').overrideWithValue(false),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: ChatBottomArea(
                chatId: 'grp-v1',
                isGroup: true,
                composerKey: GlobalKey<ChatComposerState>(),
                textController: ctrl,
                composerFocusNode: focus,
                onSend: () {},
                onCancelReply: () {},
                onCancelEdit: () {},
                onSendMedia: (_, _, {albumId, caption, isViewOnce}) async {},
                onSendLocation: ({latitude, longitude}) async {},
                onShareLiveLocation: (_) async {},
                onRestoreE2ee: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final composer = tester.widget<ChatComposer>(find.byType(ChatComposer));
      expect(composer.canSend, isFalse);

      E2eeService.instance.identityStatusNotifier.value =
          const OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.synced,
        localFingerprint: 'A',
        serverFingerprint: 'A',
      );
      await grpV1.retry(isGroup: true);
      expect(grpV1.state, E2eeRoomStatus.groupE2eeReady);
      await tester.pump(const Duration(milliseconds: 400));
    });

    test('f0a816d P0-1: SkdmDistributionReport identityPublished=false ditandai gagal penuh',
        () async {
      const unpublishedReport = SkdmDistributionReport(
        attempted: 2,
        succeeded: 0,
        failed: 2,
        identityPublished: false,
      );
      expect(unpublishedReport.allSucceeded, isFalse);
      expect(unpublishedReport.hasAnyFailure, isTrue);

      final storage = _MemStorage();
      final store = InMemorySenderKeyStore();
      final groupE2ee = GroupE2eeService(
        store: store,
        secureStorage: storage,
      );
      final fakeRepo = _FakeSkdmChatRepo();
      final dist = GroupKeyDistributionService(
        groupE2eeService: groupE2ee,
        chatRepository: fakeRepo,
        senderKeyStore: store,
        identityKeyResolver: (_) async => null,
      );
      dist.identityKeyPublisherOverrideForTest = (_, _) async => false;

      final report = await dist.distributeSenderKeyToGroupMembersDetailed(
        groupId: 'grp-unpub-1',
        currentUserId: 'u-alice',
        memberUserIds: const ['u-bob'],
        forceResend: true,
      );
      expect(report.identityPublished, isFalse);
      expect(report.attempted, 1);
      expect(report.succeeded, 0);
      expect(report.failed, 1);
      expect(report.hasAnyFailure, isTrue);
      expect(report.allSucceeded, isFalse);
      final ourKey = await groupE2ee.getOrGenerateOurSenderKey('grp-unpub-1');
      expect(
        (await store.getHolderLedger('grp-unpub-1', ourKey.keyId)).holders,
        isEmpty,
      );
    });

    test('f0a816d P0-2: ex-member ditolak fail-closed untuk meta SKDM tanpa mengirim SKDM atau balasan',
        () async {
      final repo = ChatRepository(SupabaseService());
      final states = <String, ({
        String requestMsgId,
        String controlMsgId,
        String status,
        DateTime updatedAtUtc,
      })>{};
      var skdmSent = 0;
      var replySent = 0;

      repo.getOutboundControlResendRequestStateOverrideForTest =
          (id) async => states[id];
      repo.upsertOutboundControlResendRequestStateOverrideForTest = ({
        required String requestMsgId,
        required String controlMsgId,
        required String status,
      }) async {
        states[requestMsgId] = (
          requestMsgId: requestMsgId,
          controlMsgId: controlMsgId,
          status: status,
          updatedAtUtc: DateTime.now().toUtc(),
        );
      };
      repo.deleteOutboundControlResendRequestStateOverrideForTest =
          (id) async => states.remove(id);
      repo.loadOutboundControlResendMetaOverrideForTest = (id) async => (
            controlMsgId: id,
            roomId: 'dm-1',
            kind: 'skdm',
            targetId: 'grp-secret-1',
            payloadJson: null,
          );
      repo.areBothActiveGroupMembersOverrideForTest = ({
        required String groupId,
        required String currentUserId,
        required String peerUserId,
      }) async =>
          false;
      repo.resendOutboundControlOverrideForTest = ({
        required String roomId,
        required String kind,
        required String targetId,
        String? payloadJson,
        required String requesterId,
      }) async {
        skdmSent++;
        return const SkdmDistributionReport(
          attempted: 1,
          succeeded: 1,
          failed: 0,
        );
      };
      repo.sendOutboundControlResendReplyOverrideForTest = ({
        required String roomId,
        required String replyToId,
        required String text,
      }) async {
        replySent++;
      };

      final req = _msg(
        id: 'req-ex-member-1',
        roomId: 'dm-1',
        senderId: 'u-ex-member',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'ctrl-skdm-1',
      );
      final ok = await repo.handleIncomingResendRequestIfOutboundControl(
        roomId: 'dm-1',
        requestMsg: req,
        currentUserId: 'u-alice',
      );
      expect(ok, isFalse);
      expect(skdmSent, 0);
      expect(replySent, 0);
      expect(states.containsKey('req-ex-member-1'), isFalse);
      expect(repo.pendingOutboundControlResendRetryIds, isNot(contains('req-ex-member-1')));
    });

    test('f0a816d P1-1: syncPeerIdentityFreezeStateSerialized memakai composite generation sesudah closeSession',
        () async {
      final v2 = ProtocolV2Service.instance;
      const peerId = 'peer-gen-f0a';
      await v2.closeSession();
      final genAfterClose = v2.currentPeerFreezeGeneration(peerId);
      expect(genAfterClose, greaterThanOrEqualTo(1000000));

      const changedEval = PeerKeyEvaluation(
        status: PeerKeyTrustStatus.changedFromVerified,
        currentFingerprint: 'NEW-FP',
        previousFingerprint: 'OLD-FP',
        shouldShowBanner: true,
      );
      await v2.syncPeerIdentityFreezeStateSerialized(
        peerId,
        changedEval,
        expectedGeneration: genAfterClose,
      );
      expect(v2.isPeerFrozen(peerId), isTrue);

      // Generation basi dari sebelum closeSession / rotasi ditolak.
      const unfreezeEval = PeerKeyEvaluation(
        status: PeerKeyTrustStatus.verified,
        currentFingerprint: 'NEW-FP',
        shouldShowBanner: false,
      );
      await v2.syncPeerIdentityFreezeStateSerialized(
        peerId,
        unfreezeEval,
        expectedGeneration: genAfterClose - 1000000,
      );
      expect(v2.isPeerFrozen(peerId), isTrue);

      // Generation saat ini tetap diterima untuk memperbarui status.
      final freshGen = v2.currentPeerFreezeGeneration(peerId);
      await v2.syncPeerIdentityFreezeStateSerialized(
        peerId,
        unfreezeEval,
        expectedGeneration: freshGen,
      );
      expect(v2.isPeerFrozen(peerId), isFalse);
    });

    test('f0a816d P1-2: shouldBlockKeyBannerDismiss memblokir verified, Ed25519-only, stale eval, dan frozen',
        () {
      expect(
        shouldBlockKeyBannerDismiss(eval: null, storedRecord: null),
        isTrue,
      );
      expect(
        shouldBlockKeyBannerDismiss(
          eval: const PeerKeyEvaluation(
            status: PeerKeyTrustStatus.changedFromUnverified,
            currentFingerprint: '',
            shouldShowBanner: true,
          ),
          storedRecord: null,
        ),
        isTrue,
      );
      expect(
        shouldBlockKeyBannerDismiss(
          eval: const PeerKeyEvaluation(
            status: PeerKeyTrustStatus.changedFromUnverified,
            currentFingerprint: 'FP-A',
            shouldShowBanner: true,
          ),
          storedRecord: null,
          isPeerFrozen: true,
        ),
        isTrue,
      );
      expect(
        shouldBlockKeyBannerDismiss(
          eval: const PeerKeyEvaluation(
            status: PeerKeyTrustStatus.verified,
            currentFingerprint: 'FP-A',
            shouldShowBanner: false,
          ),
          storedRecord: null,
        ),
        isTrue,
      );
      expect(
        shouldBlockKeyBannerDismiss(
          eval: const PeerKeyEvaluation(
            status: PeerKeyTrustStatus.changedFromVerified,
            currentFingerprint: 'FP-B',
            previousFingerprint: 'FP-A',
            shouldShowBanner: true,
          ),
          storedRecord: null,
        ),
        isTrue,
      );
      expect(
        shouldBlockKeyBannerDismiss(
          eval: const PeerKeyEvaluation(
            status: PeerKeyTrustStatus.changedFromUnverified,
            currentFingerprint: 'FP-A',
            currentEd25519Fingerprint: 'ED-NEW',
            previousEd25519Fingerprint: 'ED-OLD',
            hasEd25519Changed: true,
            ed25519Verified: true,
            shouldShowBanner: true,
          ),
          storedRecord: null,
        ),
        isTrue,
      );
      expect(
        shouldBlockKeyBannerDismiss(
          eval: const PeerKeyEvaluation(
            status: PeerKeyTrustStatus.changedFromUnverified,
            currentFingerprint: 'FP-A',
            shouldShowBanner: true,
          ),
          storedRecord: const PeerKeyTrustRecord(
            fingerprint: 'FP-A',
            isVerified: true,
          ),
        ),
        isTrue,
      );
      expect(
        shouldBlockKeyBannerDismiss(
          eval: const PeerKeyEvaluation(
            status: PeerKeyTrustStatus.changedFromUnverified,
            currentFingerprint: 'FP-B',
            shouldShowBanner: true,
          ),
          storedRecord: const PeerKeyTrustRecord(
            fingerprint: 'FP-A',
            isVerified: false,
            callAuthPinned: true,
          ),
        ),
        isTrue,
      );
      // Kasus non-terverifikasi boleh ditutup tanpa verifikasi.
      expect(
        shouldBlockKeyBannerDismiss(
          eval: const PeerKeyEvaluation(
            status: PeerKeyTrustStatus.changedFromUnverified,
            currentFingerprint: 'FP-B',
            previousFingerprint: 'FP-A',
            shouldShowBanner: true,
          ),
          storedRecord: const PeerKeyTrustRecord(
            fingerprint: 'FP-A',
            isVerified: false,
          ),
        ),
        isFalse,
      );
    });

    test('f0a816d P1-4: grup v>=1 tetap preparing saat identitas uninitialized atau clean-slate pending',
        () async {
      final prevStatus = E2eeService.instance.identityStatusNotifier.value;
      addTearDown(() async {
        E2eeService.instance.identityStatusNotifier.value = prevStatus;
      });
      E2eeService.instance.identityStatusNotifier.value =
          const OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.uninitialized,
      );

      final notifier = E2eeRoomStatusNotifier('grp-clean-slate-1');
      addTearDown(notifier.dispose);

      notifier.configureForRoom(isGroup: true, encryptionVersion: 1);
      expect(notifier.state, E2eeRoomStatus.preparing);

      await notifier.initializeRoomSecurity(
        isGroup: true,
        encryptionVersion: 1,
      );
      expect(notifier.state, E2eeRoomStatus.preparing);

      E2eeService.instance.identityStatusNotifier.value =
          const OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.synced,
      );
      expect(notifier.state, E2eeRoomStatus.groupE2eeReady);
    });

    test('f0a816d P1-5: session-epoch membatalkan future in-flight, state mismatch fail-closed, retry transient, dan cooldown fallback',
        () async {
      final repo = ChatRepository(SupabaseService());
      addTearDown(repo.clearOutboundControlResendMemoryState);

      final states = <String, ({
        String requestMsgId,
        String controlMsgId,
        String status,
        DateTime updatedAtUtc,
      })>{};
      final replies = <String>[];
      var sendAttempts = 0;

      repo.getOutboundControlResendRequestStateOverrideForTest =
          (id) async => states[id];
      repo.upsertOutboundControlResendRequestStateOverrideForTest = ({
        required String requestMsgId,
        required String controlMsgId,
        required String status,
      }) async {
        states[requestMsgId] = (
          requestMsgId: requestMsgId,
          controlMsgId: controlMsgId,
          status: status,
          updatedAtUtc: DateTime.now().toUtc(),
        );
      };
      repo.deleteOutboundControlResendRequestStateOverrideForTest =
          (id) async => states.remove(id);
      repo.hasOutboundReplySinceOverrideForTest = ({
        required String roomId,
        required String replyToId,
        required String senderId,
        required DateTime sinceUtc,
        String? expectedContent,
      }) async =>
          false;
      repo.areBothActiveGroupMembersOverrideForTest = ({
        required String groupId,
        required String currentUserId,
        required String peerUserId,
      }) async =>
          true;
      repo.sendOutboundControlResendReplyOverrideForTest = ({
        required String roomId,
        required String replyToId,
        required String text,
      }) async {
        replies.add(text);
      };

      // 1) State target mismatch -> fail-closed & tidak di-retry.
      states['req-mismatch-1'] = (
        requestMsgId: 'req-mismatch-1',
        controlMsgId: 'ctrl-OTHER',
        status: 'control_sent',
        updatedAtUtc: DateTime.now().toUtc(),
      );
      repo.loadOutboundControlResendMetaOverrideForTest = (id) async => (
            controlMsgId: id,
            roomId: 'dm-1',
            kind: 'skdm',
            targetId: 'grp-1',
            payloadJson: null,
          );
      final mismatchOk = await repo.handleIncomingResendRequestIfOutboundControl(
        roomId: 'dm-1',
        requestMsg: _msg(
          id: 'req-mismatch-1',
          roomId: 'dm-1',
          senderId: 'u-bob',
          content: GroupE2eeService.groupResendRequestText,
          replyToId: 'ctrl-REAL',
        ),
        currentUserId: 'u-alice',
      );
      expect(mismatchOk, isFalse);
      expect(replies, isEmpty);
      expect(
        repo.pendingOutboundControlResendRetryIds,
        isNot(contains('req-mismatch-1')),
      );

      // 2) Clear-session saat SKDM in-flight -> dibatalkan tanpa balasan / completed.
      final gate = Completer<void>();
      repo.resendOutboundControlOverrideForTest = ({
        required String roomId,
        required String kind,
        required String targetId,
        String? payloadJson,
        required String requesterId,
      }) async {
        sendAttempts++;
        await gate.future;
        return const SkdmDistributionReport(
          attempted: 1,
          succeeded: 1,
          failed: 0,
        );
      };
      final oldSessionFuture = repo.handleIncomingResendRequestIfOutboundControl(
        roomId: 'dm-1',
        requestMsg: _msg(
          id: 'req-epoch-1',
          roomId: 'dm-1',
          senderId: 'u-bob',
          content: GroupE2eeService.groupResendRequestText,
          replyToId: 'ctrl-epoch-1',
        ),
        currentUserId: 'u-alice',
      );
      await Future<void>.delayed(Duration.zero);
      repo.clearOutboundControlResendMemoryState();
      gate.complete();
      expect(await oldSessionFuture, isFalse);
      expect(replies, isEmpty);
      expect(states['req-epoch-1']?.status, isNot('completed'));
      expect(sendAttempts, 1);

      // 3) Retry terjadwal setelah kegagalan SKDM sementara & sukses saat pulih.
      var shouldFail = true;
      repo.resendOutboundControlOverrideForTest = ({
        required String roomId,
        required String kind,
        required String targetId,
        String? payloadJson,
        required String requesterId,
      }) async {
        if (shouldFail) {
          return const SkdmDistributionReport(
            attempted: 1,
            succeeded: 0,
            failed: 1,
            failedMemberIds: ['u-bob'],
          );
        }
        return const SkdmDistributionReport(
          attempted: 1,
          succeeded: 1,
          failed: 0,
        );
      };
      final reqRetry = _msg(
        id: 'req-retry-1',
        roomId: 'dm-1',
        senderId: 'u-bob',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'ctrl-retry-1',
      );
      expect(
        await repo.handleIncomingResendRequestIfOutboundControl(
          roomId: 'dm-1',
          requestMsg: reqRetry,
          currentUserId: 'u-alice',
        ),
        isFalse,
      );
      expect(repo.pendingOutboundControlResendRetryIds, contains('req-retry-1'));
      shouldFail = false;
      await repo.retryPendingOutboundControlResends();
      expect(states['req-retry-1']?.status, 'completed');
      expect(
        repo.pendingOutboundControlResendRetryIds,
        isNot(contains('req-retry-1')),
      );

      // 4) Fallback SKDM recovery rate-limited per peer (60s cooldown).
      var fallbackCalls = 0;
      repo.loadOutboundControlResendMetaOverrideForTest = (_) async => null;
      repo.loadLocalMessageOverrideForTest = (_) async => null;
      repo.isOwnOutboundControlMessageOverrideForTest = ({
        required String roomId,
        required String controlMsgId,
        required String currentUserId,
      }) async =>
          true;
      repo.recoverSharedGroupSkdmForPeerOverrideForTest = ({
        required String requesterId,
        required String currentUserId,
      }) async {
        fallbackCalls++;
        return (
          sharedGroupCount: 1,
          report: const SkdmDistributionReport(
            attempted: 1,
            succeeded: 1,
            failed: 0,
          ),
        );
      };
      final okFirst = await repo.handleIncomingResendRequestIfOutboundControl(
        roomId: 'dm-1',
        requestMsg: _msg(
          id: 'req-fb-1',
          roomId: 'dm-1',
          senderId: 'u-charlie',
          content: GroupE2eeService.groupResendRequestText,
          replyToId: 'ctrl-fb-1',
        ),
        currentUserId: 'u-alice',
      );
      expect(okFirst, isTrue);
      expect(fallbackCalls, 1);

      final okSecond = await repo.handleIncomingResendRequestIfOutboundControl(
        roomId: 'dm-1',
        requestMsg: _msg(
          id: 'req-fb-2',
          roomId: 'dm-1',
          senderId: 'u-charlie',
          content: GroupE2eeService.groupResendRequestText,
          replyToId: 'ctrl-fb-2',
        ),
        currentUserId: 'u-alice',
      );
      expect(okSecond, isFalse);
      expect(fallbackCalls, 1);
      expect(repo.pendingOutboundControlResendRetryIds, contains('req-fb-2'));
    });

    test('f0a816d P1-5: meta v2_append_only kedaluwarsa/target terhapus & balasan lama sentinel',
        () async {
      final repo = ChatRepository(SupabaseService());
      addTearDown(repo.clearOutboundControlResendMemoryState);

      final states = <String, ({
        String requestMsgId,
        String controlMsgId,
        String status,
        DateTime updatedAtUtc,
      })>{};
      final replies = <String>[];
      var resentCount = 0;

      repo.getOutboundControlResendRequestStateOverrideForTest =
          (id) async => states[id];
      repo.upsertOutboundControlResendRequestStateOverrideForTest = ({
        required String requestMsgId,
        required String controlMsgId,
        required String status,
      }) async {
        states[requestMsgId] = (
          requestMsgId: requestMsgId,
          controlMsgId: controlMsgId,
          status: status,
          updatedAtUtc: DateTime.now().toUtc(),
        );
      };
      repo.deleteOutboundControlResendRequestStateOverrideForTest =
          (id) async => states.remove(id);
      repo.hasOutboundReplySinceOverrideForTest = ({
        required String roomId,
        required String replyToId,
        required String senderId,
        required DateTime sinceUtc,
        String? expectedContent,
      }) async =>
          false;
      repo.resendOutboundControlOverrideForTest = ({
        required String roomId,
        required String kind,
        required String targetId,
        String? payloadJson,
        required String requesterId,
      }) async {
        resentCount++;
        return const SkdmDistributionReport(
          attempted: 1,
          succeeded: 1,
          failed: 0,
        );
      };
      repo.sendOutboundControlResendReplyOverrideForTest = ({
        required String roomId,
        required String replyToId,
        required String text,
      }) async {
        replies.add(text);
      };

      // Target lokal sudah kedaluwarsa -> jangan kirim ulang edit, balas jujur.
      final editEnv = V2AppendOnlyEnvelope.edit(
        targetMessageId: 'msg-target-exp',
        newBody: 'teks baru',
        editedAtMs: DateTime.now().toUtc().millisecondsSinceEpoch,
      );
      repo.loadOutboundControlResendMetaOverrideForTest = (id) async => (
            controlMsgId: id,
            roomId: 'dm-1',
            kind: 'v2_append_only',
            targetId: 'msg-target-exp',
            payloadJson: editEnv.encodeJson(),
          );
      repo.loadLocalMessageOverrideForTest = (id) async => _msg(
            id: id,
            roomId: 'dm-1',
            senderId: 'u-alice',
            content: 'lama',
          ).copyWith(
            autoDeleteAt:
                DateTime.now().toUtc().subtract(const Duration(minutes: 1)),
          );
      final okExp = await repo.handleIncomingResendRequestIfOutboundControl(
        roomId: 'dm-1',
        requestMsg: _msg(
          id: 'req-v2-exp-1',
          roomId: 'dm-1',
          senderId: 'u-bob',
          content: GroupE2eeService.groupResendRequestText,
          replyToId: 'ctrl-v2-exp-1',
        ),
        currentUserId: 'u-alice',
      );
      expect(okExp, isTrue);
      expect(resentCount, 0);
      expect(
        replies,
        contains(
          GroupResendMarkerResolver.controlMetaMissingUnavailableReplyText,
        ),
      );

      // Balasan pemulihan lama tidak boleh menyembunyikan sentinel untuk request baru.
      final tBase = DateTime.utc(2027, 1, 1, 1, 0);
      final sentinel = _msg(
        id: 'ctrl-sent-1',
        roomId: 'dm-1',
        senderId: 'u-alice',
        content: '[Pesan terenkripsi tidak dapat didekripsi]',
        createdAt: tBase,
      ).copyWith(isControlEvent: true, isPermanentDecryptFailure: true);
      final oldReply = _msg(
        id: 'reply-old-1',
        roomId: 'dm-1',
        senderId: 'u-alice',
        content: GroupResendMarkerResolver.controlSkdmResentReplyText,
        replyToId: 'ctrl-sent-1',
        createdAt: tBase.add(const Duration(seconds: 5)),
      );
      final newerRequest = _msg(
        id: 'req-new-1',
        roomId: 'dm-1',
        senderId: 'u-bob',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'ctrl-sent-1',
        createdAt: tBase.add(const Duration(seconds: 30)),
      );
      expect(
        GroupResendMarkerResolver.isFulfilledPermanentControlSentinel(
          message: sentinel,
          messages: [sentinel, oldReply, newerRequest],
        ),
        isFalse,
      );
      final newReply = oldReply.copyWith(
        id: 'reply-new-1',
        createdAt: tBase.add(const Duration(seconds: 35)),
      );
      expect(
        GroupResendMarkerResolver.isFulfilledPermanentControlSentinel(
          message: sentinel,
          messages: [sentinel, oldReply, newerRequest, newReply],
        ),
        isTrue,
      );

      // Struktural: lib/app.dart memasang isAppLockedCheck di luar if (user != null)
      // dan pada _recoverConnectivity().
      final appSrc = File('lib/app.dart').readAsStringSync();
      final lockAssignIdx = appSrc.indexOf(
        'ref.read(chatRepositoryProvider).isAppLockedCheck =',
      );
      final userCheckIdx = appSrc.indexOf('ref.read(authProvider).user != null');
      expect(lockAssignIdx, greaterThan(0));
      expect(userCheckIdx, greaterThan(lockAssignIdx));
      final recoverIdx = appSrc.indexOf('void _recoverConnectivity()');
      expect(
        appSrc.indexOf(
          'ref.read(chatRepositoryProvider).isAppLockedCheck =',
          recoverIdx,
        ),
        greaterThan(recoverIdx),
      );
    });

    test('f0a816d P1-5: pemulihan pasca gagal tulis completed & fallback control_sent:fallback_skdm tanpa kirim ulang',
        () async {
      final repo = ChatRepository(SupabaseService());
      addTearDown(repo.clearOutboundControlResendMemoryState);

      final states = <String, ({
        String requestMsgId,
        String controlMsgId,
        String status,
        DateTime updatedAtUtc,
      })>{};
      final sentReplyTexts = <String>[];
      var controlSendCount = 0;
      var fallbackRecoveryCount = 0;
      var failCompletedUpsertOnce = true;

      repo.getOutboundControlResendRequestStateOverrideForTest =
          (id) async => states[id];
      repo.upsertOutboundControlResendRequestStateOverrideForTest = ({
        required String requestMsgId,
        required String controlMsgId,
        required String status,
      }) async {
        if (status == 'completed' && failCompletedUpsertOnce) {
          failCompletedUpsertOnce = false;
          throw StateError('simulasi gagal tulis completed');
        }
        states[requestMsgId] = (
          requestMsgId: requestMsgId,
          controlMsgId: controlMsgId,
          status: status,
          updatedAtUtc: DateTime.now().toUtc(),
        );
      };
      repo.deleteOutboundControlResendRequestStateOverrideForTest =
          (id) async => states.remove(id);
      repo.areBothActiveGroupMembersOverrideForTest = ({
        required String groupId,
        required String currentUserId,
        required String peerUserId,
      }) async =>
          true;
      repo.hasOutboundReplySinceOverrideForTest = ({
        required String roomId,
        required String replyToId,
        required String senderId,
        required DateTime sinceUtc,
        String? expectedContent,
      }) async {
        if (expectedContent == null) return sentReplyTexts.isNotEmpty;
        return sentReplyTexts.contains(expectedContent);
      };
      repo.loadOutboundControlResendMetaOverrideForTest = (id) async => (
            controlMsgId: id,
            roomId: 'dm-1',
            kind: 'skdm',
            targetId: 'grp-1',
            payloadJson: null,
          );
      repo.resendOutboundControlOverrideForTest = ({
        required String roomId,
        required String kind,
        required String targetId,
        String? payloadJson,
        required String requesterId,
      }) async {
        controlSendCount++;
        return const SkdmDistributionReport(
          attempted: 1,
          succeeded: 1,
          failed: 0,
        );
      };
      repo.sendOutboundControlResendReplyOverrideForTest = ({
        required String roomId,
        required String replyToId,
        required String text,
      }) async {
        sentReplyTexts.add(text);
      };

      final req = _msg(
        id: 'req-post-send-1',
        roomId: 'dm-1',
        senderId: 'u-bob',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'ctrl-post-send-1',
      );
      expect(
        await repo.handleIncomingResendRequestIfOutboundControl(
          roomId: 'dm-1',
          requestMsg: req,
          currentUserId: 'u-alice',
        ),
        isFalse,
      );
      expect(controlSendCount, 1);
      expect(
        sentReplyTexts,
        [GroupResendMarkerResolver.controlSkdmResentReplyText],
      );
      expect(states['req-post-send-1']?.status, 'control_sent');

      // Retry pasca-kegagalan DB: 0 duplikat kontrol, 0 duplikat balasan -> completed.
      expect(
        await repo.handleIncomingResendRequestIfOutboundControl(
          roomId: 'dm-1',
          requestMsg: req,
          currentUserId: 'u-alice',
        ),
        isTrue,
      );
      expect(controlSendCount, 1);
      expect(sentReplyTexts.length, 1);
      expect(states['req-post-send-1']?.status, 'completed');

      // Fallback crash recovery dengan status control_sent:fallback_skdm ->
      // 0 panggilan ulang _recoverSharedGroupSkdmForPeer.
      sentReplyTexts.clear();
      repo.loadOutboundControlResendMetaOverrideForTest = (_) async => null;
      repo.recoverSharedGroupSkdmForPeerOverrideForTest = ({
        required String requesterId,
        required String currentUserId,
      }) async {
        fallbackRecoveryCount++;
        return (
          sharedGroupCount: 1,
          report: const SkdmDistributionReport(
            attempted: 1,
            succeeded: 1,
            failed: 0,
          ),
        );
      };
      states['req-fb-recover-1'] = (
        requestMsgId: 'req-fb-recover-1',
        controlMsgId: 'ctrl-fb-recover-1',
        status: 'control_sent:fallback_skdm',
        updatedAtUtc: DateTime.now().toUtc(),
      );
      final reqFbRecover = _msg(
        id: 'req-fb-recover-1',
        roomId: 'dm-1',
        senderId: 'u-bob',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'ctrl-fb-recover-1',
      );
      expect(
        await repo.handleIncomingResendRequestIfOutboundControl(
          roomId: 'dm-1',
          requestMsg: reqFbRecover,
          currentUserId: 'u-alice',
        ),
        isTrue,
      );
      expect(fallbackRecoveryCount, 0);
      expect(
        sentReplyTexts,
        [GroupResendMarkerResolver.controlMetaMissingSkdmResyncedReplyText],
      );
      expect(states['req-fb-recover-1']?.status, 'completed');
    });
  });
}

class _FakeContactSettingsChatRepo extends ChatRepository {
  _FakeContactSettingsChatRepo() : super(SupabaseService());

  @override
  Future<RoomParticipantPreferences?> getRoomPreferences(String roomId) async =>
      null;

  @override
  Future<DateTime?> getLastSeen(String profileId) async => null;

  @override
  Future<bool> isRoomProtocolV2Active(String roomId) async => false;
}

class _FakeBlockRepo extends BlockRepository {
  _FakeBlockRepo() : super(SupabaseService());

  @override
  Future<bool> isBlocked(String blockedId) async => false;
}

class _FakeAuthRepo extends AuthRepository {
  _FakeAuthRepo() : super(SupabaseService());
}

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier() : super(_FakeAuthRepo()) {
    state = AuthState(
      user: const User(
        id: 'u-alice',
        appMetadata: {},
        userMetadata: {},
        aud: 'authenticated',
        createdAt: '2026-12-31T00:00:00Z',
      ),
    );
  }
}

class _FakeContactsNotifier extends ContactsNotifier {
  _FakeContactsNotifier(Ref ref) : super(ContactRepository(SupabaseService()), ref) {
    state = const AsyncValue.data([]);
  }

  @override
  Future<void> refreshContacts({bool forceLoading = false}) async {
    state = const AsyncValue.data([]);
  }
}

class _FakeChatRoomsNotifier extends ChatRoomsNotifier {
  _FakeChatRoomsNotifier(super.repo, super.ref) {
    state = const AsyncValue.data([]);
  }

  @override
  Future<void> refreshRooms({bool forceLoading = false}) async {
    state = const AsyncValue.data([]);
  }
}

class _FakeHiddenRoomIdsNotifier extends HiddenRoomIdsNotifier {
  _FakeHiddenRoomIdsNotifier() : super(PrivateContactRepository()) {
    state = const <String>{};
  }
}

class _FakeHiddenContactUserIdsNotifier extends HiddenContactUserIdsNotifier {
  _FakeHiddenContactUserIdsNotifier() : super(PrivateContactRepository()) {
    state = const <String>{};
  }
}

class _FakeSkdmChatRepo extends ChatRepository {
  _FakeSkdmChatRepo() : super(SupabaseService());

  bool throwFrozen = false;

  @override
  Future<String> createRoom(
    String otherUserId,
    String roomType, {
    bool screenshotProtectionEnabled = false,
  }) async =>
      'dm-$otherUserId';

  @override
  Future<Message> sendMessage(
    String roomId,
    String content, {
    String? mediaUrl,
    MessageType type = MessageType.text,
    bool isViewOnce = false,
    String? replyToId,
    DateTime? autoDeleteAt,
    bool isGroup = false,
    bool isForwarded = false,
  }) async {
    if (throwFrozen) {
      throw ProtocolV2IdentityFreezeException(
        peerUserId: 'peer-bob',
        message: 'frozen',
      );
    }
    return _msg(
      id: 'skdm-sent-1',
      roomId: roomId,
      senderId: 'u-alice',
      content: content,
      type: type,
    );
  }
}
