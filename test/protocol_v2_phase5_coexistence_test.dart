import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/protocol_v2_group_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';

class _CoexBridge implements ProtocolV2NativeBridge {
  bool initialized = false;
  final List<String> pending = [
    PendingStagedEntry.buildDmKey(
      accountId: 'u-1',
      peerUserId: 'peer-1',
      roomId: 'room-1',
      messageId: 'crash-pending-1',
    ),
  ];
  String? lastSignedFp;

  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async {
    initialized = true;
    return BigInt.one;
  }

  @override
  Future<void> closeEngine({
    required BigInt handleId,
    required BigInt? masterKeySlotId,
  }) async {
    initialized = false;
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
  }) async =>
      plaintextBytes(messageId);

  List<int> plaintextBytes(String s) => utf8.encode(s);

  @override
  Future<bool> ackMessagePersisted({
    required BigInt handleId,
    required String messageId,
  }) async {
    final decoded = jsonDecode(messageId) as Map<String, dynamic>;
    final key = decoded['namespace'] == 'group'
        ? PendingStagedEntry.buildGroupKey(
            accountId: 'u-1',
            groupId: decoded['group_id'] as String,
            senderId: decoded['sender_id'] as String,
            messageId: decoded['message_id'] as String,
          )
        : PendingStagedEntry.buildDmKey(
            accountId: 'u-1',
            peerUserId: decoded['peer_user_id'] as String,
            roomId: decoded['room_id'] as String,
            messageId: decoded['message_id'] as String,
          );
    return pending.remove(key);
  }

  @override
  Future<List<String>> listPendingStaged({required BigInt handleId}) async =>
      List<String>.from(pending);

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
  Future<List<int>> signSdpFingerprint({
    required BigInt handleId,
    required String callId,
    required String dtlsFingerprint,
  }) async {
    lastSignedFp = dtlsFingerprint;
    return utf8.encode('sig:$callId:$dtlsFingerprint');
  }

  @override
  Future<bool> verifySdpFingerprint({
    required List<int> peerEd25519,
    required String callId,
    required String dtlsFingerprint,
    required List<int> signature,
  }) async {
    final expected = utf8.encode('sig:$callId:$dtlsFingerprint');
    if (signature.length != expected.length) return false;
    for (var i = 0; i < signature.length; i++) {
      if (signature[i] != expected[i]) return false;
    }
    return true;
  }
}

class _CoexTransport implements ProtocolV2RemoteTransport {
  int publishCalls = 0;

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async =>
      {'olm_otk_count': 0, 'bundle_serial': null};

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
  }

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('bootstrapSession menjadi no-op saat ENABLE_PROTOCOL_V2 default false',
      () async {
    expect(kEnableProtocolV2, isFalse);
    final bridge = _CoexBridge();
    final transport = _CoexTransport();
    final service = ProtocolV2Service(bridge: bridge, transport: transport);

    final res = await service.bootstrapSession(
      userId: 'u-1',
      dbPath: '/tmp/no.redb',
      deviceId: 'dev-1',
      deviceEpoch: 1,
    );
    expect(res.enabled, isFalse);
    expect(res.refilledPrekeys, isFalse);
    expect(res.pendingStagedDrained, 0);
    expect(bridge.initialized, isFalse);
    expect(transport.publishCalls, 0);
  });

  test('bootstrapSession aktif menginisialisasi engine, refill, & drain staging',
      () async {
    final bridge = _CoexBridge();
    final transport = _CoexTransport();
    final service = ProtocolV2Service(bridge: bridge, transport: transport)
      ..protocolV2EnabledOverride = true;
    final drained = <PendingStagedEntry>[];

    final res = await service.bootstrapSession(
      userId: 'u-1',
      dbPath: '/tmp/yes.redb',
      deviceId: 'dev-1',
      deviceEpoch: 1,
      onPendingStaged: (entry) async => drained.add(entry),
    );
    expect(res.enabled, isTrue);
    expect(res.refilledPrekeys, isTrue);
    expect(res.pendingStagedDrained, 1);
    expect(drained.map((e) => e.messageId), ['crash-pending-1']);
    expect(drained.single.namespace, V2StagedNamespace.dm);
    expect(drained.single.peerUserId, 'peer-1');
    expect(drained.single.roomId, 'room-1');
    expect(bridge.initialized, isTrue);
    expect(transport.publishCalls, 1);
  });

  test('Quick Win D-10 signCallSdp & verifyCallSdp memvalidasi DTLS fingerprint',
      () async {
    final bridge = _CoexBridge();
    final service = ProtocolV2Service(
      bridge: bridge,
      transport: _CoexTransport(),
    )..protocolV2EnabledOverride = true;
    await service.ensureInitialized(userId: 'u-1', dbPath: '/tmp/sdp.redb');

    const sdp =
        'v=0\r\na=fingerprint:sha-256 AA:BB:CC:DD:EE:FF:00:11\r\nm=audio 9\r\n';
    const tamperedSdp =
        'v=0\r\na=fingerprint:sha-256 11:22:33:44:55:66:77:88\r\nm=audio 9\r\n';

    final sig = await service.signCallSdp(callId: 'call-1', sdp: sdp);
    expect(sig, isNotNull);
    expect(bridge.lastSignedFp, 'sha-256:AA:BB:CC:DD:EE:FF:00:11');
    expect(
      await service.verifyCallSdp(
        peerEd25519: List<int>.filled(32, 2),
        callId: 'call-1',
        sdp: sdp,
        signatureB64: sig!,
      ),
      isTrue,
    );
    expect(
      await service.verifyCallSdp(
        peerEd25519: List<int>.filled(32, 2),
        callId: 'call-1',
        sdp: tamperedSdp,
        signatureB64: sig,
      ),
      isFalse,
    );
    expect(
      await service.signCallSdp(callId: 'call-1', sdp: 'v=0\r\n'),
      isNull,
    );
  });

  test('Matriks koeksistensi grup v0 membeku bila seluruh anggota sudah di v2',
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
        roomEncryptionVersion: 2,
        allActiveMembersOnV2: true,
      ),
      isFalse,
    );
  });

  test('isV2WireEnvelope & normalizeClaimedBundleForRust valid', () {
    expect(
      ProtocolV2Service.isV2WireEnvelope(
        '{"header":{"v":2,"sender_id":"a"},"nonce":[],"ciphertext":[]}',
      ),
      isTrue,
    );
    expect(
      ProtocolV2Service.isV2WireEnvelope('{"v":1,"ct":"abc"}'),
      isFalse,
    );

    final normalized = ProtocolV2Service.normalizeClaimedBundleForRust({
      'profile_id': 'peer-1',
      'device_id': 'dev-1',
      'device_epoch': 2,
      'bundle_version': 2,
      'bundle_serial': 3,
      'identity_x25519': base64Encode(List<int>.filled(32, 1)),
      'identity_ed25519': base64Encode(List<int>.filled(32, 2)),
      'olm_otk': {
        'key_id': 'otk-abc',
        'public_key': base64Encode(List<int>.filled(32, 3)),
        'signature': base64Encode(List<int>.filled(64, 6)),
      },
      'pq_pk': base64Encode(List<int>.filled(1184, 4)),
      'bundle_signature': base64Encode(List<int>.filled(64, 5)),
    });
    expect(normalized['user_id'], 'peer-1');
    expect(normalized['device_epoch'], 2);
    expect(normalized['serial'], 3);
    expect(normalized['olm_otk_key_id'], 'otk-abc');
    expect((normalized['identity'] as Map)['x25519'], hasLength(32));
    expect(normalized['olm_otk'], hasLength(32));
    expect(normalized['olm_otk_signature'], hasLength(64));
    expect(normalized['pq_pk'], hasLength(1184));
  });
}
