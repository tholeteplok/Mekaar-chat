import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/protocol_v2_decryption_coordinator.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';

class _FakeBridge implements ProtocolV2NativeBridge {
  final List<String> events = [];
  final Set<String> staged = {};
  int refillCalls = 0;
  String _accountId = 'u-test';

  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async {
    _accountId = userId;
    return BigInt.one;
  }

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
  }) async {
    refillCalls++;
    return jsonEncode({
      'olm_one_time_keys': [
        {
          'key_id': 'otk-1',
          'public_key': List<int>.filled(32, 9),
          'signature': List<int>.filled(64, 8),
        },
      ],
    });
  }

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
      '11111 22222 33333 44444 55555 66666 77777 88888 99999 00000 12345 67890';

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
  }) async {
    final req = jsonDecode(envelopeJson) as Map<String, dynamic>;
    final roomId = req['expected_room_id'] as String;
    events.add('start:$messageId');
    staged.add(
      PendingStagedEntry.buildDmKey(
        accountId: _accountId,
        peerUserId: peerUserId,
        roomId: roomId,
        messageId: messageId,
      ),
    );
    await Future<void>.delayed(
      Duration(milliseconds: messageId == 'm1' ? 35 : 5),
    );
    events.add('end:$messageId');
    return utf8.encode('plain:$messageId');
  }

  @override
  Future<bool> ackMessagePersisted({
    required BigInt handleId,
    required String messageId,
  }) async {
    final decoded = jsonDecode(messageId) as Map<String, dynamic>;
    final rawId = decoded['message_id'] as String;
    final key = PendingStagedEntry.buildDmKey(
      accountId: _accountId,
      peerUserId: decoded['peer_user_id'] as String,
      roomId: decoded['room_id'] as String,
      messageId: rawId,
    );
    events.add('ack:$rawId');
    return staged.remove(key);
  }

  @override
  Future<List<String>> listPendingStaged({required BigInt handleId}) async =>
      staged.toList()..sort();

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

class _FakeTransport implements ProtocolV2RemoteTransport {
  @override
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  ) async =>
      const PeerBundleLookupResult(status: PeerBundleLookupStatus.notFound);
  int olmCount = 5;
  bool hasBundle = false;
  int publishCalls = 0;

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async => {
        'olm_otk_count': olmCount,
        'bundle_serial': hasBundle ? 1 : null,
      };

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
  }) async {
    publishCalls++;
    hasBundle = true;
    olmCount = 50;
  }

  @override
  Future<Map<String, dynamic>> claimPrekeyBundle(String targetProfileId) async =>
      {'profile_id': targetProfileId};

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('Dekripsi 1:1 diserialkan per peerUserId (D-16 B dual room)', () async {
    final bridge = _FakeBridge();
    final transport = _FakeTransport();
    final service = ProtocolV2Service(bridge: bridge, transport: transport);
    await service.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/a.redb');
    final coordinator = ProtocolV2DecryptionCoordinator(service: service);

    final f1 = coordinator.decryptAndPersistDirect(
      messageId: 'm1',
      peerUserId: 'peer-bob',
      peerX25519: List<int>.filled(32, 1),
      peerEd25519: List<int>.filled(32, 2),
      envelopeJson: '{}',
      expectedRoomId: 'room-normal',
      expectedSenderId: 'peer-bob',
      persistLocal: (_) async {},
    );
    final f2 = coordinator.decryptAndPersistDirect(
      messageId: 'm2',
      peerUserId: 'peer-bob',
      peerX25519: List<int>.filled(32, 1),
      peerEd25519: List<int>.filled(32, 2),
      envelopeJson: '{}',
      expectedRoomId: 'room-guardian',
      expectedSenderId: 'peer-bob',
      persistLocal: (_) async {},
    );

    await Future.wait([f1, f2]);
    // m1 wajib selesai & di-ack sebelum m2 mulai.
    expect(bridge.events, [
      'start:m1',
      'end:m1',
      'ack:m1',
      'start:m2',
      'end:m2',
      'ack:m2',
    ]);
  });

  test('Two-Phase Staging tidak memanggil ack saat persistLocal gagal', () async {
    final bridge = _FakeBridge();
    final service = ProtocolV2Service(
      bridge: bridge,
      transport: _FakeTransport(),
    );
    await service.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/b.redb');
    final coordinator = ProtocolV2DecryptionCoordinator(service: service);

    await expectLater(
      coordinator.decryptAndPersistDirect(
        messageId: 'crash-1',
        peerUserId: 'peer-bob',
        peerX25519: List<int>.filled(32, 1),
        peerEd25519: List<int>.filled(32, 2),
        envelopeJson: '{}',
        expectedRoomId: 'room-normal',
        expectedSenderId: 'peer-bob',
        persistLocal: (_) async => throw Exception('SQLCipher I/O failure'),
      ),
      throwsException,
    );
    final crashKey = PendingStagedEntry.buildDmKey(
      accountId: 'u-alice',
      peerUserId: 'peer-bob',
      roomId: 'room-normal',
      messageId: 'crash-1',
    );
    expect(bridge.staged, contains(crashKey));
    expect(bridge.events.where((e) => e == 'ack:crash-1'), isEmpty);

    // Retry setelah crash berhasil dan membersihkan staging.
    final drained = <PendingStagedEntry>[];
    final count = await coordinator.drainPendingStaged(
      onPendingStaged: (entry) async => drained.add(entry),
    );
    expect(count, 1);
    expect(drained.single.namespace, V2StagedNamespace.dm);
    expect(drained.single.accountId, 'u-alice');
    expect(drained.single.peerUserId, 'peer-bob');
    expect(drained.single.roomId, 'room-normal');
    expect(drained.single.messageId, 'crash-1');

    await coordinator.decryptAndPersistDirect(
      messageId: 'crash-1',
      peerUserId: 'peer-bob',
      peerX25519: List<int>.filled(32, 1),
      peerEd25519: List<int>.filled(32, 2),
      envelopeJson: '{}',
      expectedRoomId: 'room-normal',
      expectedSenderId: 'peer-bob',
      persistLocal: (_) async {},
    );
    expect(bridge.staged, isEmpty);
  });

  test('publishAndRefillPrekeys hanya refill saat < 20 atau belum publish',
      () async {
    final bridge = _FakeBridge();
    final transport = _FakeTransport();
    final service = ProtocolV2Service(bridge: bridge, transport: transport);
    await service.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/c.redb');

    final didRefill1 = await service.publishAndRefillPrekeys(
      deviceId: 'dev-1',
      deviceEpoch: 1,
    );
    expect(didRefill1, isTrue);
    expect(bridge.refillCalls, 1);
    expect(transport.publishCalls, 1);

    // Sekarang olm_otk_count = 50 >= 20 -> lewati refill.
    final didRefill2 = await service.publishAndRefillPrekeys(
      deviceId: 'dev-1',
      deviceEpoch: 1,
    );
    expect(didRefill2, isFalse);
    expect(bridge.refillCalls, 1);
  });
}
