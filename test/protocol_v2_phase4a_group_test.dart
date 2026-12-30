import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/protocol_v2_decryption_coordinator.dart';
import 'package:mekaar_chat/data/services/protocol_v2_group_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/src/rust/api/protocol_v2_api.dart' as rust_v2;

class _FakeV2Bridge implements ProtocolV2NativeBridge {
  final List<String> encryptedForPeers = [];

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
  }) async =>
      true;
  @override
  Future<String> computeSafetyNumber({
    required BigInt handleId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
  }) async =>
      '';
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
  }) async {
    encryptedForPeers.add('$peerUserId@$roomId');
    return '{"v":2,"peer":"$peerUserId"}';
  }

  @override
  Future<List<int>> decryptEnvelopeJson({
    required BigInt handleId,
    required String messageId,
    required String peerUserId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
    required String envelopeJson,
  }) async =>
      const [];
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

class _FakeV2Transport implements ProtocolV2RemoteTransport {
  @override
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  ) async =>
      const PeerBundleLookupResult(status: PeerBundleLookupStatus.notFound);
  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async => const {};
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
  Future<Map<String, dynamic>> claimPrekeyBundle(String targetProfileId) async =>
      const {};
  @override
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String targetProfileId,
  ) async =>
      (x25519: List<int>.filled(32, 1), ed25519: List<int>.filled(32, 2));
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

class _FakeGroupBridge implements ProtocolV2GroupNativeBridge {
  bool nextRotated = false;
  final List<String> acked = [];
  final Set<String> distributed = {};

  @override
  Future<String> ensureSenderKeyJson({
    required BigInt handleId,
    required String groupId,
    required int nowMs,
  }) async =>
      '{"key_id":1}';

  @override
  Future<bool> registerSkdmJson({
    required BigInt handleId,
    required String skdmJson,
    required int nowMs,
  }) async =>
      true;

  @override
  Future<String> encryptGroupJson({
    required BigInt handleId,
    required String groupId,
    required List<int> plaintext,
    required int nowMs,
  }) async =>
      '{"v":1,"gid":"$groupId"}';

  @override
  Future<List<int>> decryptGroupJson({
    required BigInt handleId,
    required String messageId,
    required String envelopeJson,
    required int nowMs,
  }) async =>
      utf8.encode('pt:$messageId');

  @override
  Future<rust_v2.V2GroupSyncDto> syncMembers({
    required BigInt handleId,
    required String groupId,
    required List<String> currentMembers,
    required int nowMs,
  }) async =>
      rust_v2.V2GroupSyncDto(
        rotated: nextRotated,
        newSkdmJson: nextRotated ? '{"key_id":2}' : null,
        removedMembers: nextRotated ? const ['charlie'] : const [],
        addedMembers: const [],
      );

  @override
  Future<void> markSkdmDistributed({
    required BigInt handleId,
    required String groupId,
    required int keyId,
    required List<String> memberIds,
  }) async =>
      distributed.addAll(memberIds);

  @override
  Future<List<String>> pendingSkdmRecipients({
    required BigInt handleId,
    required String groupId,
    required int keyId,
    required List<String> currentMembers,
  }) async =>
      currentMembers.where((m) => !distributed.contains(m)).toList();

  @override
  Future<void> clearGroup({
    required BigInt handleId,
    required String groupId,
  }) async =>
      distributed.clear();

  @override
  Future<bool> ackMessagePersisted({
    required BigInt handleId,
    required String messageId,
  }) async {
    final decoded = jsonDecode(messageId) as Map<String, dynamic>;
    acked.add(decoded['message_id'] as String);
    return true;
  }
}

class _FakeGroupTransport implements ProtocolV2GroupRemoteTransport {
  int bumpCalls = 0;

  @override
  Future<int?> bumpGroupEpoch(String roomId) async {
    bumpCalls++;
    return 1 + bumpCalls;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('isGroupV0Frozen membekukan grup v0 hanya bila semua anggota aktif di v2',
      () {
    expect(
      ProtocolV2GroupService.isGroupV0Frozen(
        isGroup: true,
        roomEncryptionVersion: 0,
        allActiveMembersOnV2: true,
      ),
      isTrue,
    );
    expect(
      ProtocolV2GroupService.isGroupV0Frozen(
        isGroup: true,
        roomEncryptionVersion: 0,
        allActiveMembersOnV2: false,
      ),
      isFalse,
    );
    expect(
      ProtocolV2GroupService.isGroupV0Frozen(
        isGroup: true,
        roomEncryptionVersion: 1,
        allActiveMembersOnV2: true,
      ),
      isFalse,
    );
    expect(
      ProtocolV2GroupService.isGroupV0Frozen(
        isGroup: false,
        roomEncryptionVersion: 0,
        allActiveMembersOnV2: true,
      ),
      isFalse,
    );
  });

  test('syncMembersAndRotateIfNeeded memanggil bumpGroupEpoch hanya saat rotasi',
      () async {
    final gBridge = _FakeGroupBridge();
    final gTransport = _FakeGroupTransport();
    final v2Service = ProtocolV2Service(
      bridge: _FakeV2Bridge(),
      transport: _FakeV2Transport(),
    );
    final service = ProtocolV2GroupService(
      bridge: gBridge,
      transport: gTransport,
      protocolV2Service: v2Service,
      coordinator: ProtocolV2DecryptionCoordinator(service: v2Service),
    );

    gBridge.nextRotated = false;
    final res1 = await service.syncMembersAndRotateIfNeeded(
      handleId: BigInt.one,
      groupId: 'grp-1',
      currentMembers: const ['alice', 'bob'],
    );
    expect(res1.rotated, isFalse);
    expect(gTransport.bumpCalls, 0);

    gBridge.nextRotated = true;
    final res2 = await service.syncMembersAndRotateIfNeeded(
      handleId: BigInt.one,
      groupId: 'grp-1',
      currentMembers: const ['alice', 'bob'],
    );
    expect(res2.rotated, isTrue);
    expect(res2.bumpedGroupEpoch, 2);
    expect(gTransport.bumpCalls, 1);
  });

  test('distributePendingSkdmViaV2 mengenkripsi SKDM via sesi 1:1 v2', () async {
    final v2Bridge = _FakeV2Bridge();
    final v2Service = ProtocolV2Service(
      bridge: v2Bridge,
      transport: _FakeV2Transport(),
    );
    await v2Service.ensureInitialized(userId: 'alice', dbPath: '/tmp/g.redb');
    final gBridge = _FakeGroupBridge();
    final service = ProtocolV2GroupService(
      bridge: gBridge,
      transport: _FakeGroupTransport(),
      protocolV2Service: v2Service,
      coordinator: ProtocolV2DecryptionCoordinator(service: v2Service),
    );

    final sent = <String>[];
    final delivered = await service.distributePendingSkdmViaV2(
      handleId: BigInt.one,
      groupId: 'grp-2',
      keyId: 1,
      skdmJson: '{"key_id":1}',
      currentMembers: const ['bob', 'charlie'],
      sendControlEnvelope: (peer, env) async => sent.add(peer),
    );
    expect(delivered, ['bob', 'charlie']);
    expect(sent, ['bob', 'charlie']);
    expect(v2Bridge.encryptedForPeers, ['bob@grp-2', 'charlie@grp-2']);
    expect(gBridge.distributed, {'bob', 'charlie'});
  });

  test('decryptAndPersistGroupMessage tidak ack bila persistLocal gagal',
      () async {
    final gBridge = _FakeGroupBridge();
    final v2Service = ProtocolV2Service(
      bridge: _FakeV2Bridge(),
      transport: _FakeV2Transport(),
    );
    final service = ProtocolV2GroupService(
      bridge: gBridge,
      transport: _FakeGroupTransport(),
      protocolV2Service: v2Service,
      coordinator: ProtocolV2DecryptionCoordinator(service: v2Service),
    );

    await expectLater(
      service.decryptAndPersistGroupMessage(
        handleId: BigInt.one,
        groupId: 'grp-3',
        expectedSenderId: 'bob',
        messageId: 'gm-1',
        envelopeJson: '{}',
        persistLocal: (_) async => throw Exception('DB error'),
      ),
      throwsException,
    );
    expect(gBridge.acked, isEmpty);

    final pt = await service.decryptAndPersistGroupMessage(
      handleId: BigInt.one,
      groupId: 'grp-3',
      expectedSenderId: 'bob',
      messageId: 'gm-1',
      envelopeJson: '{}',
      persistLocal: (_) async {},
    );
    expect(utf8.decode(pt), 'pt:gm-1');
    expect(gBridge.acked, ['gm-1']);
  });
}
