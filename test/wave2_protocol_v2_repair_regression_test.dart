import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_decryption_coordinator.dart';
import 'package:mekaar_chat/data/services/protocol_v2_group_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/src/rust/api/protocol_v2_api.dart' as rust_v2;
import 'package:shared_preferences/shared_preferences.dart';

class _StrictWave2Bridge implements ProtocolV2NativeBridge {
  final List<Map<String, dynamic>> initRequests = [];
  final List<bool> initAllowIdentityFlags = [];
  final List<Map<String, dynamic>> decryptRequests = [];
  final List<Map<String, dynamic>> ackPayloads = [];
  final Set<String> stagedKeys = {};
  int decryptCalls = 0;
  String _accountId = 'u-bob';

  String _dmKey(String peer, String room, String msgId) =>
      PendingStagedEntry.buildDmKey(
        accountId: _accountId,
        peerUserId: peer,
        roomId: room,
        messageId: msgId,
      );

  String _grpKey(String group, String sender, String msgId) =>
      PendingStagedEntry.buildGroupKey(
        accountId: _accountId,
        groupId: group,
        senderId: sender,
        messageId: msgId,
      );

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
      '11111 22222';

  @override
  Future<bool> initOutboundSession({
    required BigInt handleId,
    required String peerBundleJson,
    bool allowIdentityChange = false,
  }) async {
    final decoded = jsonDecode(peerBundleJson) as Map<String, dynamic>;
    if (decoded['expected_peer_user_id'] == null ||
        decoded['bundle'] is! Map) {
      throw StateError('CONTEXT_REQUIRED');
    }
    initRequests.add(decoded);
    initAllowIdentityFlags.add(allowIdentityChange);
    return false;
  }

  @override
  Future<String> encryptMessageJson({
    required BigInt handleId,
    required String peerUserId,
    required String roomId,
    required List<int> plaintext,
  }) async =>
      '{}';

  @override
  Future<List<int>> decryptEnvelopeJson({
    required BigInt handleId,
    required String messageId,
    required String peerUserId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
    required String envelopeJson,
  }) async {
    decryptCalls++;
    final req = jsonDecode(envelopeJson) as Map<String, dynamic>;
    if (!req.containsKey('expected_room_id') ||
        !req.containsKey('expected_sender_id') ||
        req['envelope'] is! Map) {
      throw StateError('CONTEXT_REQUIRED');
    }
    decryptRequests.add(req);
    final expRoom = req['expected_room_id'] as String;
    final expSender = req['expected_sender_id'] as String;
    final env = req['envelope'] as Map<String, dynamic>;
    final header = env['header'] as Map<String, dynamic>;
    if (expSender != peerUserId || header['sender_id'] != expSender) {
      throw StateError('SENDER_ID_MISMATCH');
    }
    if (header['room_id'] != expRoom) {
      throw StateError(
        'ROOM_ID_MISMATCH: header.room_id (${header['room_id']}) != expected_room_id ($expRoom)',
      );
    }
    if (req['peer_bundle_json'] == null ||
        (req['peer_bundle_json'] as String).trim().isEmpty) {
      throw StateError('PEER_BUNDLE_REQUIRED');
    }
    stagedKeys.add(_dmKey(peerUserId, expRoom, messageId));
    return utf8.encode('plain:$expRoom:$messageId');
  }

  @override
  Future<bool> ackMessagePersisted({
    required BigInt handleId,
    required String messageId,
  }) async {
    final req = jsonDecode(messageId) as Map<String, dynamic>;
    ackPayloads.add(req);
    final ns = req['namespace'];
    if (ns == 'dm') {
      return stagedKeys.remove(
        _dmKey(
          req['peer_user_id'] as String,
          req['room_id'] as String,
          req['message_id'] as String,
        ),
      );
    }
    if (ns == 'group') {
      return stagedKeys.remove(
        _grpKey(
          req['group_id'] as String,
          req['sender_id'] as String,
          req['message_id'] as String,
        ),
      );
    }
    throw StateError('ACK_NAMESPACE_REQUIRED');
  }

  @override
  Future<List<String>> listPendingStaged({required BigInt handleId}) async =>
      stagedKeys.toList()..sort();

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

class _StrictWave2GroupBridge implements ProtocolV2GroupNativeBridge {
  _StrictWave2GroupBridge(this._shared);

  final _StrictWave2Bridge _shared;
  final List<Map<String, dynamic>> decryptRequests = [];

  @override
  Future<String> ensureSenderKeyJson({
    required BigInt handleId,
    required String groupId,
    required int nowMs,
  }) async =>
      '{}';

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
      '{}';

  @override
  Future<List<int>> decryptGroupJson({
    required BigInt handleId,
    required String messageId,
    required String envelopeJson,
    required int nowMs,
  }) async {
    final req = jsonDecode(envelopeJson) as Map<String, dynamic>;
    decryptRequests.add(req);
    final expGroup = req['expected_group_id'] as String;
    final expSender = req['expected_sender_id'] as String;
    final env = req['envelope'] as Map<String, dynamic>;
    if (env['gid'] != expGroup) {
      throw StateError('GROUP_ID_MISMATCH');
    }
    if (env['sid'] != expSender) {
      throw StateError('SENDER_ID_MISMATCH');
    }
    _shared.stagedKeys.add(_shared._grpKey(expGroup, expSender, messageId));
    return utf8.encode('grp:$expGroup:$messageId');
  }

  @override
  Future<rust_v2.V2GroupSyncDto> syncMembers({
    required BigInt handleId,
    required String groupId,
    required List<String> currentMembers,
    required int nowMs,
  }) =>
      throw UnimplementedError();

  @override
  Future<void> markSkdmDistributed({
    required BigInt handleId,
    required String groupId,
    required int keyId,
    required List<String> memberIds,
  }) async {}

  @override
  Future<List<String>> pendingSkdmRecipients({
    required BigInt handleId,
    required String groupId,
    required int keyId,
    required List<String> currentMembers,
  }) async =>
      const [];

  @override
  Future<void> clearGroup({
    required BigInt handleId,
    required String groupId,
  }) async {}

  @override
  Future<bool> ackMessagePersisted({
    required BigInt handleId,
    required String messageId,
  }) =>
      _shared.ackMessagePersisted(handleId: handleId, messageId: messageId);
}

class _Wave2Transport implements ProtocolV2RemoteTransport {
  @override
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  ) async =>
      const PeerBundleLookupResult(status: PeerBundleLookupStatus.notFound);
  List<int> xBytes = List<int>.filled(32, 11);
  List<int> edBytes = List<int>.filled(32, 12);

  Map<String, dynamic> _signedRow(String targetProfileId) => {
        'profile_id': targetProfileId,
        'device_id': 'dev-peer',
        'device_epoch': 1,
        'bundle_version': 2,
        'bundle_serial': 1,
        'identity_x25519': base64Encode(xBytes),
        'identity_ed25519': base64Encode(edBytes),
        'pq_pk': base64Encode(List<int>.filled(1184, 3)),
        'bundle_signature': base64Encode(List<int>.filled(64, 4)),
      };

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async => {
        'olm_otk_count': 50,
        'bundle_serial': 1,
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
  }) async {}

  @override
  Future<Map<String, dynamic>> claimPrekeyBundle(String targetProfileId) async =>
      {
        ..._signedRow(targetProfileId),
        'used_fallback': false,
        'olm_otk': {
          'key_id': 'otk-1',
          'public_key': base64Encode(List<int>.filled(32, 5)),
          'signature': base64Encode(List<int>.filled(64, 6)),
          'is_fallback': false,
        },
      };

  @override
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String targetProfileId,
  ) async =>
      (x25519: xBytes, ed25519: edBytes);

  @override
  Future<Map<String, dynamic>?> fetchPeerSignedIdentityBundle(
    String targetProfileId,
  ) async =>
      _signedRow(targetProfileId);

  @override
  Future<bool> hasPeerBundle(String targetProfileId) async => true;

  @override
  Future<bool> upgradeRoomEncryptionV2(String roomId) async => true;
}

class _StubSupabaseService extends SupabaseService {
  @override
  String? get currentUserId => 'u-bob';
}

class _StubGroupTransport implements ProtocolV2GroupRemoteTransport {
  @override
  Future<int?> bumpGroupEpoch(String roomId) async => 2;
}

class _NullKeyTrustService extends Fake implements E2eeKeyTrustService {
  @override
  Future<PeerKeyTrustRecord?> readRecordStrict({
    required String ownerUserId,
    required String peerUserId,
    KeyTrustNamespace namespace = KeyTrustNamespace.v2,
  }) async =>
      null;

  @override
  Future<PeerKeyEvaluation> evaluatePeerFingerprint({
    required String ownerUserId,
    required String peerUserId,
    required String currentFingerprint,
    String? currentEd25519Fingerprint,
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
    bool? persistIfEmpty,
  }) =>
      Future.error(StateError('trust unavailable'));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fixedUtc = DateTime.parse('2026-12-30T00:00:00Z');

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  String buildV2Envelope({
    required String roomId,
    required String senderId,
  }) =>
      jsonEncode({
        'header': {
          'v': 2,
          'sender_id': senderId,
          'room_id': roomId,
          'pq_epoch': 1,
          'pq_ct': null,
          'pq_ephemeral_pk': null,
          'pq_ephemeral_sig': null,
          'pq_ack_epoch': null,
          'olm_is_prekey': true,
        },
        'nonce': List<int>.filled(24, 1),
        'ciphertext': [1, 2, 3, 4],
      });

  test('test_wave2_redirect_lintas_ruang_lewat_pemanggil_dart_ditolak', () async {
    final bridge = _StrictWave2Bridge();
    final transport = _Wave2Transport();
    final trust = E2eeKeyTrustService.forTesting(
      secureStorage: const FlutterSecureStorage(),
    );
    final service = ProtocolV2Service(
      bridge: bridge,
      transport: transport,
      keyTrustService: trust,
    )..protocolV2EnabledOverride = true;
    await service.ensureInitialized(userId: 'u-bob', dbPath: '/tmp/w2_redir.redb');
    final coordinator = ProtocolV2DecryptionCoordinator(service: service);

    final saved = <Message>[];
    final repo = ChatRepository(_StubSupabaseService())
      ..protocolV2ServiceOverrideForTest = service
      ..protocolV2CoordinatorOverrideForTest = coordinator
      ..loadLocalMessageOverrideForTest = ((_) async => null)
      ..saveLocalMessageOverrideForTest = ((m) async => saved.add(m));

    // (a) Amplop dienkripsi untuk room-normal tetapi dikirim lewat room-guardian.
    final redirectedMsg = Message(
      id: 'm-redir-1',
      roomId: 'room-guardian',
      senderId: 'peer-alice',
      content: buildV2Envelope(roomId: 'room-normal', senderId: 'peer-alice'),
      type: MessageType.text,
      isEncrypted: true,
      encryptionVersion: 2,
      createdAt: fixedUtc,
      updatedAt: fixedUtc,
    );
    final redirRes = await repo.decryptAndHandleDirectMessage(
      roomId: 'room-guardian',
      msg: redirectedMsg,
      currentUserId: 'u-bob',
    );
    expect(redirRes.isUndecryptable, isTrue);
    expect(redirRes.isPermanentDecryptFailure, isTrue);
    expect(saved, isEmpty);
    expect(bridge.ackPayloads, isEmpty);
    expect(bridge.decryptRequests.last['expected_room_id'], 'room-guardian');
    expect(bridge.decryptRequests.last['expected_sender_id'], 'peer-alice');
    expect(bridge.decryptRequests.last['peer_bundle_json'], isA<String>());

    // (b) msg.roomId != roomId argumen ditolak langsung di ChatRepository sebelum menyentuh bridge.
    final beforeCalls = bridge.decryptCalls;
    final mismatchedRowMsg = Message(
      id: 'm-redir-2',
      roomId: 'room-normal',
      senderId: 'peer-alice',
      content: buildV2Envelope(roomId: 'room-normal', senderId: 'peer-alice'),
      type: MessageType.text,
      isEncrypted: true,
      encryptionVersion: 2,
      createdAt: fixedUtc,
      updatedAt: fixedUtc,
    );
    final mismatchRes = await repo.decryptAndHandleDirectMessage(
      roomId: 'room-guardian',
      msg: mismatchedRowMsg,
      currentUserId: 'u-bob',
    );
    expect(mismatchRes.isUndecryptable, isTrue);
    expect(mismatchRes.isPermanentDecryptFailure, isTrue);
    expect(bridge.decryptCalls, beforeCalls);
    expect(saved, isEmpty);

    // (c) Ruang & pengirim cocok -> sukses, tersimpan lokal, dan ack ter-namespace DM.
    final okRes = await repo.decryptAndHandleDirectMessage(
      roomId: 'room-normal',
      msg: mismatchedRowMsg,
      currentUserId: 'u-bob',
    );
    expect(okRes.isUndecryptable, isFalse);
    expect(okRes.content, 'plain:room-normal:m-redir-2');
    expect(saved.map((m) => m.id), ['m-redir-2']);
    expect(bridge.ackPayloads.last, {
      'namespace': 'dm',
      'peer_user_id': 'peer-alice',
      'room_id': 'room-normal',
      'message_id': 'm-redir-2',
    });
  });

  test('test_wave2_jalur_dart_wajibkan_konteks_room_sender_dan_peer_bundle',
      () async {
    final bridge = _StrictWave2Bridge();
    final gBridge = _StrictWave2GroupBridge(bridge);
    final transport = _Wave2Transport();
    final service = ProtocolV2Service(bridge: bridge, transport: transport)
      ..protocolV2EnabledOverride = true;
    await service.ensureInitialized(userId: 'u-bob', dbPath: '/tmp/w2_ctx.redb');
    final groupService = ProtocolV2GroupService(
      bridge: gBridge,
      transport: _StubGroupTransport(),
      protocolV2Service: service,
      coordinator: ProtocolV2DecryptionCoordinator(service: service),
    );

    final validEnv = buildV2Envelope(roomId: 'r-1', senderId: 'peer-alice');

    // Empty expectedRoomId/expectedSenderId ditolak.
    await expectLater(
      () => service.decryptDirectEnvelope(
        messageId: 'm1',
        peerUserId: 'peer-alice',
        peerX25519: transport.xBytes,
        peerEd25519: transport.edBytes,
        envelopeJson: validEnv,
        expectedRoomId: ' ',
        expectedSenderId: 'peer-alice',
      ),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      () => service.decryptDirectEnvelope(
        messageId: 'm2',
        peerUserId: 'peer-alice',
        peerX25519: transport.xBytes,
        peerEd25519: transport.edBytes,
        envelopeJson: validEnv,
        expectedRoomId: 'r-1',
        expectedSenderId: 'peer-mallory',
      ),
      throwsA(isA<StateError>()),
    );

    // fetchPeerIdentityWithBundle mengambil signed bundle dan meneruskannya ke bridge.
    final idWithBundle =
        await service.fetchPeerIdentityWithBundle('peer-alice');
    expect(idWithBundle?.bundleJson, isNotNull);
    await service.decryptDirectEnvelope(
      messageId: 'm3',
      peerUserId: 'peer-alice',
      peerX25519: idWithBundle!.x25519,
      peerEd25519: idWithBundle.ed25519,
      envelopeJson: validEnv,
      expectedRoomId: 'r-1',
      expectedSenderId: 'peer-alice',
    );
    expect(bridge.decryptRequests.last['peer_bundle_json'], idWithBundle.bundleJson);

    // Group service wajib membungkus expected_group_id dan expected_sender_id.
    final gEnv = jsonEncode({'v': 1, 'gid': 'grp-1', 'sid': 'peer-alice'});
    final gPt = await groupService.decryptAndPersistGroupMessage(
      handleId: BigInt.one,
      groupId: 'grp-1',
      expectedSenderId: 'peer-alice',
      messageId: 'gm-1',
      envelopeJson: gEnv,
      persistLocal: (_) async {},
    );
    expect(utf8.decode(gPt), 'grp:grp-1:gm-1');
    expect(gBridge.decryptRequests.last['expected_group_id'], 'grp-1');
    expect(gBridge.decryptRequests.last['expected_sender_id'], 'peer-alice');

    // Cross-group envelope ditolak.
    await expectLater(
      () => groupService.decryptAndPersistGroupMessage(
        handleId: BigInt.one,
        groupId: 'grp-other',
        expectedSenderId: 'peer-alice',
        messageId: 'gm-2',
        envelopeJson: gEnv,
        persistLocal: (_) async {},
      ),
      throwsA(isA<StateError>()),
    );
  });

  test('test_wave2_pisahkan_konsen_ganti_identitas_dan_timpa_sesi', () async {
    final bridge = _StrictWave2Bridge();
    final transport = _Wave2Transport();
    final trust = E2eeKeyTrustService.forTesting(
      secureStorage: const FlutterSecureStorage(),
    );
    final service = ProtocolV2Service(
      bridge: bridge,
      transport: transport,
      keyTrustService: trust,
    )..protocolV2EnabledOverride = true;
    await service.ensureInitialized(userId: 'u-bob', dbPath: '/tmp/w2_cons.redb');

    // 1. Kontak pertama (TOFU unverified): allowIdentityChange=false, allow_session_overwrite=false.
    await service.ensurePeerSession(peerUserId: 'peer-1');
    expect(bridge.initAllowIdentityFlags.last, isFalse);
    expect(bridge.initRequests.last['allow_session_overwrite'], isFalse);

    // 2. Timpa sesi eksplisit dengan identitas sama: allowIdentityChange tetap false!
    await service.ensurePeerSession(
      peerUserId: 'peer-1',
      allowSessionOverwrite: true,
    );
    expect(bridge.initAllowIdentityFlags.last, isFalse);
    expect(bridge.initRequests.last['allow_session_overwrite'], isTrue);

    // 3. Evaluasi trust gagal (null) tidak boleh jatuh ke allowIdentityChange=true.
    final nullTrustSvc = ProtocolV2Service(
      bridge: bridge,
      transport: transport,
      keyTrustService: _NullKeyTrustService(),
    )..protocolV2EnabledOverride = true;
    await nullTrustSvc.ensureInitialized(
      userId: 'u-bob',
      dbPath: '/tmp/w2_cons_null.redb',
    );
    await nullTrustSvc.ensurePeerSession(peerUserId: 'peer-null');
    expect(bridge.initAllowIdentityFlags.last, isFalse);
    expect(bridge.initRequests.last['allow_session_overwrite'], isFalse);

    // 4. Kontak verified berubah kunci tanpa forceAcceptVerifiedChange dibekukan penuh.
    final xFp = E2eeService.getPublicKeyFingerprint(base64Encode(transport.xBytes));
    await trust.markVerified(
      ownerUserId: 'u-bob',
      peerUserId: 'peer-ver',
      currentFingerprint: xFp,
      namespace: KeyTrustNamespace.v2,
    );
    transport.xBytes = List<int>.filled(32, 99);
    transport.edBytes = List<int>.filled(32, 98);
    await expectLater(
      () => service.ensurePeerSession(
        peerUserId: 'peer-ver',
        allowSessionOverwrite: true,
      ),
      throwsA(isA<ProtocolV2IdentityFreezeException>()),
    );

    // Dengan forceAcceptVerifiedChange=true -> allowIdentityChange=true, allow_session_overwrite tetap terpisah (false).
    await service.ensurePeerSession(
      peerUserId: 'peer-ver',
      forceAcceptVerifiedChange: true,
    );
    expect(bridge.initAllowIdentityFlags.last, isTrue);
    expect(bridge.initRequests.last['allow_session_overwrite'], isFalse);

    // 5. Kontak unverified TOFU berubah kunci -> allowIdentityChange=true, allow_session_overwrite tetap false.
    await service.ensurePeerSession(peerUserId: 'peer-1');
    expect(bridge.initAllowIdentityFlags.last, isTrue);
    expect(bridge.initRequests.last['allow_session_overwrite'], isFalse);
  });

  test('test_wave2_ack_staging_per_namespace_dart_dm_dan_grup', () async {
    final bridge = _StrictWave2Bridge();
    final gBridge = _StrictWave2GroupBridge(bridge);
    final transport = _Wave2Transport();
    final service = ProtocolV2Service(bridge: bridge, transport: transport)
      ..protocolV2EnabledOverride = true;
    await service.ensureInitialized(userId: 'u-bob', dbPath: '/tmp/w2_ack.redb');
    final coordinator = ProtocolV2DecryptionCoordinator(service: service);
    final groupService = ProtocolV2GroupService(
      bridge: gBridge,
      transport: _StubGroupTransport(),
      protocolV2Service: service,
      coordinator: coordinator,
    );

    final idBundle =
        (await service.fetchPeerIdentityWithBundle('peer-alice'))!.bundleJson!;
    final normEnv = buildV2Envelope(roomId: 'room-normal', senderId: 'peer-alice');
    final guardEnv =
        buildV2Envelope(roomId: 'room-guardian', senderId: 'peer-alice');
    final grpEnv = jsonEncode({'v': 1, 'gid': 'grp-1', 'sid': 'peer-alice'});

    // Stage message_id sama di 3 namespace dengan persistLocal menahan ack untuk 2 lainnya.
    await expectLater(
      () => coordinator.decryptAndPersistDirect(
        messageId: 'same-id',
        peerUserId: 'peer-alice',
        peerX25519: transport.xBytes,
        peerEd25519: transport.edBytes,
        envelopeJson: guardEnv,
        expectedRoomId: 'room-guardian',
        expectedSenderId: 'peer-alice',
        peerBundleJson: idBundle,
        persistLocal: (_) async => throw StateError('hold guardian'),
      ),
      throwsA(isA<StateError>()),
    );
    await expectLater(
      () => groupService.decryptAndPersistGroupMessage(
        handleId: BigInt.one,
        groupId: 'grp-1',
        expectedSenderId: 'peer-alice',
        messageId: 'same-id',
        envelopeJson: grpEnv,
        persistLocal: (_) async => throw StateError('hold group'),
      ),
      throwsA(isA<StateError>()),
    );

    // Sukses & ack DM room-normal TIDAK menghapus guardian maupun grup.
    await coordinator.decryptAndPersistDirect(
      messageId: 'same-id',
      peerUserId: 'peer-alice',
      peerX25519: transport.xBytes,
      peerEd25519: transport.edBytes,
      envelopeJson: normEnv,
      expectedRoomId: 'room-normal',
      expectedSenderId: 'peer-alice',
      peerBundleJson: idBundle,
      persistLocal: (_) async {},
    );
    expect(bridge.ackPayloads.last, {
      'namespace': 'dm',
      'peer_user_id': 'peer-alice',
      'room_id': 'room-normal',
      'message_id': 'same-id',
    });
    expect(
      bridge.stagedKeys,
      containsAll([
        PendingStagedEntry.buildDmKey(
          accountId: 'u-bob',
          peerUserId: 'peer-alice',
          roomId: 'room-guardian',
          messageId: 'same-id',
        ),
        PendingStagedEntry.buildGroupKey(
          accountId: 'u-bob',
          groupId: 'grp-1',
          senderId: 'peer-alice',
          messageId: 'same-id',
        ),
      ]),
    );

    // Ack grup TIDAK menghapus DM room-guardian.
    await groupService.decryptAndPersistGroupMessage(
      handleId: BigInt.one,
      groupId: 'grp-1',
      expectedSenderId: 'peer-alice',
      messageId: 'same-id',
      envelopeJson: grpEnv,
      persistLocal: (_) async {},
    );
    expect(bridge.ackPayloads.last, {
      'namespace': 'group',
      'group_id': 'grp-1',
      'sender_id': 'peer-alice',
      'message_id': 'same-id',
    });
    expect(bridge.stagedKeys, [
      PendingStagedEntry.buildDmKey(
        accountId: 'u-bob',
        peerUserId: 'peer-alice',
        roomId: 'room-guardian',
        messageId: 'same-id',
      ),
    ]);

    // Ack DM room-guardian mengosongkan seluruh staging.
    await coordinator.decryptAndPersistDirect(
      messageId: 'same-id',
      peerUserId: 'peer-alice',
      peerX25519: transport.xBytes,
      peerEd25519: transport.edBytes,
      envelopeJson: guardEnv,
      expectedRoomId: 'room-guardian',
      expectedSenderId: 'peer-alice',
      peerBundleJson: idBundle,
      persistLocal: (_) async {},
    );
    expect(bridge.stagedKeys, isEmpty);
  });
}
