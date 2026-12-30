import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/data/services/protocol_v2_decryption_coordinator.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/data/services/system_control_payload_guard.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeBridge implements ProtocolV2NativeBridge {
  final List<String> events = [];
  Object? encryptError;
  int encryptCalls = 0;
  final Set<String> staged = {};
  String _accountId = 'user-a';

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
  }) async =>
      jsonEncode({'olm_one_time_keys': <Map<String, dynamic>>[]});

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
  }) async {
    encryptCalls++;
    final err = encryptError;
    if (err != null) throw err;
    return '{"v":2,"ciphertext":"ok"}';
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
    final req = jsonDecode(envelopeJson) as Map<String, dynamic>;
    final roomId = req['expected_room_id'] as String;
    events.add('decrypt:$messageId');
    staged.add(
      PendingStagedEntry.buildDmKey(
        accountId: _accountId,
        peerUserId: peerUserId,
        roomId: roomId,
        messageId: messageId,
      ),
    );
    return utf8.encode('halo:$messageId');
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
  int claimCalls = 0;

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async =>
      {'olm_otk_count': 20};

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
    claimCalls++;
    return {
      'identity_x25519': base64Encode(List<int>.filled(32, 1)),
      'identity_ed25519': base64Encode(List<int>.filled(32, 2)),
      'pq_pk': base64Encode(List<int>.filled(1184, 3)),
      'bundle_signature': base64Encode(List<int>.filled(64, 4)),
    };
  }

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

class _StubSupabaseService extends SupabaseService {
  @override
  String? get currentUserId => 'user-a';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const skdmPayload =
      '{"type":"group_skdm","payload":{"groupId":"grp-1","keyId":1,"ck":"SECRET_CK_TEST"}}';
  const skReqPayload =
      '{"type":"group_sk_request","payload":{"groupId":"grp-1","requesterId":"user-b","targetSenderId":"user-a","keyId":1}}';
  final fixedUtc = DateTime.parse('2026-12-21T06:00:00Z');

  setUpAll(() {
    sqfliteFfiInit();
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('Regresi SKDM & Wiring v2', () {
    test('skdm_grup_campuran_v1_v2_tidak_tampil', () {
      // Deteksi payload kontrol internal baik dari MessageType maupun raw row.
      expect(
        SystemControlPayloadGuard.isInternalControlPayload(skdmPayload),
        isTrue,
      );
      expect(
        SystemControlPayloadGuard.isInternalControlPayload(skReqPayload),
        isTrue,
      );
      expect(
        SystemControlPayloadGuard.isSystemControlMessage(
          type: MessageType.system,
          content: skdmPayload,
        ),
        isTrue,
      );
      expect(
        SystemControlPayloadGuard.isSystemControlRaw(
          msgType: 'system',
          content: skReqPayload,
        ),
        isTrue,
      );
      // Flag server is_control_event wajib menyembunyikan meski konten terenkripsi.
      expect(
        SystemControlPayloadGuard.isSystemControlRaw(
          msgType: 'system',
          content: '{"v":2,"ciphertext":"opaque"}',
          isControlEvent: true,
        ),
        isTrue,
      );
      // Pesan sistem sah tetap tampil (bukan kontrol internal).
      expect(
        SystemControlPayloadGuard.isSystemControlMessage(
          type: MessageType.system,
          content: 'Budi bergabung ke grup',
        ),
        isFalse,
      );
      expect(
        SystemControlPayloadGuard.isSystemControlMessage(
          type: MessageType.text,
          content: skdmPayload,
        ),
        isFalse,
      );
      // Pesan sistem tidak pernah diindeks FTS pencarian (A5).
      final systemMsg = Message(
        id: 'sys-skdm-1',
        roomId: 'room-1',
        senderId: 'user-b',
        content: skdmPayload,
        type: MessageType.system,
        createdAt: fixedUtc,
        updatedAt: fixedUtc,
      );
      expect(systemMsg.searchableText, isNull);
    });

    test('A5: purgeLegacyControlMessagesOnDb menghapus SKDM/SKReq legacy secara idempoten dan mempertahankan pesan sistem sah', () async {
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (database, _) async {
            await database.execute('''
              CREATE TABLE local_messages (
                id TEXT PRIMARY KEY,
                room_id TEXT NOT NULL,
                msg_type TEXT NOT NULL,
                content TEXT NOT NULL,
                is_control_event INTEGER NOT NULL DEFAULT 0
              )
            ''');
          },
        ),
      );
      addTearDown(db.close);

      await db.insert('local_messages', {
        'id': 'legacy-skdm',
        'room_id': 'r1',
        'msg_type': 'system',
        'content': skdmPayload,
        'is_control_event': 0,
      });
      await db.insert('local_messages', {
        'id': 'legacy-skreq',
        'room_id': 'r1',
        'msg_type': 'system',
        'content': skReqPayload,
        'is_control_event': 0,
      });
      await db.insert('local_messages', {
        'id': 'flagged-control',
        'room_id': 'r1',
        'msg_type': 'system',
        'content': '{"opaque":true}',
        'is_control_event': 1,
      });
      await db.insert('local_messages', {
        'id': 'legit-system',
        'room_id': 'r1',
        'msg_type': 'system',
        'content': 'Ani bergabung ke grup',
        'is_control_event': 0,
      });
      await db.insert('local_messages', {
        'id': 'normal-text',
        'room_id': 'r1',
        'msg_type': 'text',
        'content': 'Halo dunia',
        'is_control_event': 0,
      });

      final deletedFirst = await LocalMessageDatabase.instance
          .purgeLegacyControlMessagesOnDb(db, ftsAvailable: false);
      expect(deletedFirst, 3);

      final remaining = await db.query('local_messages', orderBy: 'id ASC');
      expect(
        remaining.map((r) => r['id']).toList(),
        equals(['legit-system', 'normal-text']),
      );

      final deletedSecond = await LocalMessageDatabase.instance
          .purgeLegacyControlMessagesOnDb(db, ftsAvailable: false);
      expect(deletedSecond, 0);
    });

    test('W-3: isMissingSessionError hanya cocok dengan error sesi belum ada dari Rust', () {
      expect(
        ProtocolV2Service.isMissingSessionError(
          Exception('Sesi v2 untuk peer user-b belum ada'),
        ),
        isTrue,
      );
      expect(
        ProtocolV2Service.isMissingSessionError(
          const ProtocolV2SessionMissingException(
            peerUserId: 'user-b',
            message: 'Sesi v2 untuk peer user-b belum ada',
          ),
        ),
        isTrue,
      );
      expect(
        ProtocolV2Service.isMissingSessionError(
          Exception('Enkripsi Olm gagal: bad key'),
        ),
        isFalse,
      );
      expect(
        ProtocolV2Service.isMissingSessionError(
          Exception('Network timeout'),
        ),
        isFalse,
      );
    });

    test('W-1 & W-3: encryptDirectMessage mengklasifikasikan sesi hilang vs error lain tanpa retry liar', () async {
      final bridge = _FakeBridge();
      final transport = _FakeTransport();
      final service = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
      );
      await service.ensureInitialized(userId: 'user-a', dbPath: '/tmp/test.redb');

      bridge.encryptError = Exception('Sesi v2 untuk peer user-b belum ada');
      await expectLater(
        () => service.encryptDirectMessage(
          peerUserId: 'user-b',
          roomId: 'room-1',
          plaintext: utf8.encode('hi'),
        ),
        throwsA(isA<ProtocolV2SessionMissingException>()),
      );

      bridge.encryptError = Exception('Enkripsi Olm gagal: state rusak');
      await expectLater(
        () => service.encryptDirectMessage(
          peerUserId: 'user-b',
          roomId: 'room-1',
          plaintext: utf8.encode('hi'),
        ),
        throwsA(
          isA<Exception>().having(
            (e) => e is ProtocolV2SessionMissingException,
            'isMissingSession',
            isFalse,
          ),
        ),
      );
      expect(transport.claimCalls, 0);
    });

    test('W-2 & A4: Two-Phase Staging memanggil persistLocal sebelum ack dan menahan ack saat gagal simpan', () async {
      final bridge = _FakeBridge();
      final transport = _FakeTransport();
      final service = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
      );
      await service.ensureInitialized(userId: 'user-a', dbPath: '/tmp/test.redb');
      final coordinator = ProtocolV2DecryptionCoordinator(service: service);

      await coordinator.decryptAndPersistDirect(
        messageId: 'm-ok',
        peerUserId: 'user-b',
        peerX25519: List<int>.filled(32, 1),
        peerEd25519: List<int>.filled(32, 2),
        envelopeJson: '{"v":2}',
        expectedRoomId: 'room-1',
        expectedSenderId: 'user-b',
        persistLocal: (_) async {
          bridge.events.add('persist:m-ok');
        },
      );
      expect(
        bridge.events,
        equals(['decrypt:m-ok', 'persist:m-ok', 'ack:m-ok']),
      );

      bridge.events.clear();
      await expectLater(
        () => coordinator.decryptAndPersistDirect(
          messageId: 'm-fail',
          peerUserId: 'user-b',
          peerX25519: List<int>.filled(32, 1),
          peerEd25519: List<int>.filled(32, 2),
          envelopeJson: '{"v":2}',
          expectedRoomId: 'room-1',
          expectedSenderId: 'user-b',
          persistLocal: (_) async {
            bridge.events.add('persist-fail:m-fail');
            throw StateError('disk penuh');
          },
        ),
        throwsA(isA<StateError>()),
      );
      expect(
        bridge.events,
        equals(['decrypt:m-fail', 'persist-fail:m-fail']),
      );
      final pending = await service.listPendingStaged();
      expect(pending, hasLength(1));
      expect(pending.single.namespace, V2StagedNamespace.dm);
      expect(pending.single.peerUserId, 'user-b');
      expect(pending.single.roomId, 'room-1');
      expect(pending.single.messageId, 'm-fail');
    });

    test('resolveLastMessageText tidak pernah membocorkan payload SKDM/SKReq sebagai preview', () async {
      final repo = ChatRepository(_StubSupabaseService());
      final skdmMsg = Message(
        id: 'm-skdm',
        roomId: 'room-1',
        senderId: 'user-b',
        content: skdmPayload,
        type: MessageType.system,
        isEncrypted: false,
        createdAt: fixedUtc,
        updatedAt: fixedUtc,
      );
      final preview = await repo.resolveLastMessageText(
        roomId: 'room-1',
        isGroup: false,
        contentSource: skdmMsg,
        localMsg: skdmMsg,
        isUnreadFromOther: true,
      );
      expect(preview.contains('group_skdm'), isFalse);
      expect(preview.contains('SECRET_CK_TEST'), isFalse);
      expect(preview, 'Mulai percakapan...');
    });
  });
}
