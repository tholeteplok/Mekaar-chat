import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';

class _Wave1Bridge implements ProtocolV2NativeBridge {
  int? lastExportDeviceEpoch;
  String? lastRefillDeviceId;
  int markPublishedCalls = 0;
  bool nextInitIdentityChanged = false;
  List<int>? capturedMasterKeyRef;
  Map<String, dynamic>? lastPeerBundleJson;

  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async {
    capturedMasterKeyRef = masterKey;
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
  }) async {
    lastExportDeviceEpoch = deviceEpoch;
    return jsonEncode({
      'serial': 4,
      'device_epoch': deviceEpoch,
      'identity': {
        'x25519': List<int>.filled(32, 1),
        'ed25519': List<int>.filled(32, 2),
      },
      'pq_pk': List<int>.filled(1184, 3),
      'signature': List<int>.filled(64, 4),
    });
  }

  @override
  Future<String> refillPrekeysJson({
    required BigInt handleId,
    required String deviceId,
    required int targetCount,
  }) async {
    lastRefillDeviceId = deviceId;
    return jsonEncode({
      'olm_one_time_keys': [
        {
          'key_id': 'otk-real-1',
          'public_key': List<int>.filled(32, 9),
          'signature': List<int>.filled(64, 8),
        },
        {
          'key_id': 'otk-real-2',
          'public_key': List<int>.filled(32, 10),
          'signature': List<int>.filled(64, 11),
        },
      ],
    });
  }

  @override
  Future<void> markPrekeysPublished({required BigInt handleId}) async {
    markPublishedCalls++;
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
  }) async {
    lastPeerBundleJson = jsonDecode(peerBundleJson) as Map<String, dynamic>;
    return nextInitIdentityChanged;
  }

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
      plaintextBytes('ok');

  List<int> plaintextBytes(String s) => utf8.encode(s);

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
  Future<List<int>> signSdpFingerprint({
    required BigInt handleId,
    required String callId,
    required String dtlsFingerprint,
  }) async =>
      List<int>.filled(64, 7);

  @override
  Future<bool> verifySdpFingerprint({
    required List<int> peerEd25519,
    required String callId,
    required String dtlsFingerprint,
    required List<int> signature,
  }) async =>
      true;
}

class _Wave1Transport implements ProtocolV2RemoteTransport {
  int activeEpoch = 1;
  bool shouldFailPublish = false;
  List<Map<String, String>>? lastPublishedOtks;
  int? lastPublishedEpoch;
  int fetchPeerIdentityCalls = 0;
  ({List<int> x25519, List<int> ed25519}) peerIdentity = (
    x25519: List<int>.filled(32, 1),
    ed25519: List<int>.filled(32, 2),
  );
  Map<String, dynamic>? nextClaimResponse;

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async =>
      {'olm_otk_count': 0, 'bundle_serial': null};

  @override
  Future<int> fetchActiveDeviceEpoch(String deviceId) async => activeEpoch;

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
  }) async {
    if (shouldFailPublish) {
      throw StateError('RPC publish gagal (simulasi)');
    }
    lastPublishedEpoch = deviceEpoch;
    lastPublishedOtks = olmOtks;
  }

  @override
  Future<Map<String, dynamic>> claimPrekeyBundle(String targetProfileId) async =>
      nextClaimResponse ??
      {
        'profile_id': targetProfileId,
        'device_id': 'dev-peer',
        'device_epoch': 2,
        'bundle_version': 2,
        'bundle_serial': 5,
        'identity_x25519': base64Encode(peerIdentity.x25519),
        'identity_ed25519': base64Encode(peerIdentity.ed25519),
        'olm_otk': {
          'key_id': 'peer-otk-1',
          'public_key': base64Encode(List<int>.filled(32, 20)),
          'signature': base64Encode(List<int>.filled(64, 21)),
        },
        'pq_pk': base64Encode(List<int>.filled(1184, 22)),
        'bundle_signature': base64Encode(List<int>.filled(64, 23)),
      };

  @override
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String targetProfileId,
  ) async {
    fetchPeerIdentityCalls++;
    return peerIdentity;
  }

  @override
  Future<bool> hasPeerBundle(String targetProfileId) async => true;

  @override
  Future<bool> upgradeRoomEncryptionV2(String roomId) async => true;
}

class _FakeKeyTrustService extends E2eeKeyTrustService {
  _FakeKeyTrustService()
      : super.forTesting(secureStorage: const FlutterSecureStorage());

  final Map<String, String> lastSeenByPeer = {};
  final List<({String peer, String fp, String? edFp, bool changed})> events =
      [];

  @override
  Future<PeerKeyEvaluation> evaluatePeerFingerprint({
    required String ownerUserId,
    required String peerUserId,
    required String currentFingerprint,
    String? currentEd25519Fingerprint,
  }) async {
    final prev = lastSeenByPeer[peerUserId];
    final changed = prev != null && prev != currentFingerprint;
    lastSeenByPeer[peerUserId] = currentFingerprint;
    events.add((
      peer: peerUserId,
      fp: currentFingerprint,
      edFp: currentEd25519Fingerprint,
      changed: changed,
    ));
    return PeerKeyEvaluation(
      status: changed
          ? PeerKeyTrustStatus.changedFromUnverified
          : PeerKeyTrustStatus.unverified,
      currentFingerprint: currentFingerprint,
      previousFingerprint: prev,
      shouldShowBanner: changed,
      currentEd25519Fingerprint: currentEd25519Fingerprint,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('Gelombang 1 Perbaikan Audit Protokol v2', () {
    test('F-1 & F-2: publishAndRefillPrekeys mengirim key_id + signature dan markPublished hanya setelah RPC sukses',
        () async {
      final bridge = _Wave1Bridge();
      final transport = _Wave1Transport()..shouldFailPublish = true;
      final service = ProtocolV2Service(bridge: bridge, transport: transport);
      await service.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/w1.redb');

      await expectLater(
        () => service.publishAndRefillPrekeys(
          deviceId: 'dev-a',
          deviceEpoch: 3,
        ),
        throwsA(isA<StateError>()),
      );
      expect(bridge.lastRefillDeviceId, 'dev-a');
      expect(bridge.markPublishedCalls, 0);

      transport.shouldFailPublish = false;
      final ok = await service.publishAndRefillPrekeys(
        deviceId: 'dev-a',
        deviceEpoch: 3,
      );
      expect(ok, isTrue);
      expect(bridge.markPublishedCalls, 1);
      expect(transport.lastPublishedEpoch, 3);
      expect(bridge.lastExportDeviceEpoch, 3);
      expect(transport.lastPublishedOtks, hasLength(2));
      expect(transport.lastPublishedOtks![0]['key_id'], 'otk-real-1');
      expect(transport.lastPublishedOtks![0]['signature'], isNotEmpty);
      expect(transport.lastPublishedOtks![1]['key_id'], 'otk-real-2');
      expect(transport.lastPublishedOtks![1]['signature'], isNotEmpty);
    });

    test('F-1: normalizeClaimedBundleForRust meneruskan device_epoch, key_id, dan signature serta menolak OTK tanpa signature/key_id',
        () {
      final base = <String, dynamic>{
        'profile_id': 'peer-1',
        'device_id': 'dev-1',
        'device_epoch': 4,
        'bundle_version': 2,
        'bundle_serial': 7,
        'identity_x25519': base64Encode(List<int>.filled(32, 1)),
        'identity_ed25519': base64Encode(List<int>.filled(32, 2)),
        'pq_pk': base64Encode(List<int>.filled(1184, 3)),
        'bundle_signature': base64Encode(List<int>.filled(64, 4)),
      };

      expect(
        () => ProtocolV2Service.normalizeClaimedBundleForRust({
          ...base,
          'olm_otk': {
            'public_key': base64Encode(List<int>.filled(32, 9)),
            'signature': base64Encode(List<int>.filled(64, 8)),
          },
        }),
        throwsA(isA<StateError>()),
      );

      expect(
        () => ProtocolV2Service.normalizeClaimedBundleForRust({
          ...base,
          'olm_otk': {
            'key_id': 'k1',
            'public_key': base64Encode(List<int>.filled(32, 9)),
          },
        }),
        throwsA(isA<StateError>()),
      );

      final out = ProtocolV2Service.normalizeClaimedBundleForRust({
        ...base,
        'olm_otk': {
          'key_id': 'k1',
          'public_key': base64Encode(List<int>.filled(32, 9)),
          'signature': base64Encode(List<int>.filled(64, 8)),
        },
      });
      expect(out['device_epoch'], 4);
      expect(out['olm_otk_key_id'], 'k1');
      expect(out['olm_otk_signature'], hasLength(64));
    });

    test('F-3: bootstrapSession menerima deviceEpoch dinamis dari server (bukan hardcode 1)',
        () async {
      final bridge = _Wave1Bridge();
      final transport = _Wave1Transport()..activeEpoch = 3;
      final service = ProtocolV2Service(bridge: bridge, transport: transport)
        ..protocolV2EnabledOverride = true;

      final epoch = await transport.fetchActiveDeviceEpoch('dev-x');
      expect(epoch, 3);
      await service.bootstrapSession(
        userId: 'u-alice',
        dbPath: '/tmp/w1_f3.redb',
        deviceId: 'dev-x',
        deviceEpoch: epoch,
      );
      expect(bridge.lastExportDeviceEpoch, 3);
      expect(transport.lastPublishedEpoch, 3);
    });

    test('F-8: perubahan identitas peer memicu E2eeKeyTrustService dan memperbarui cache serta refreshPeerIdentity',
        () async {
      final bridge = _Wave1Bridge();
      final transport = _Wave1Transport();
      final trust = _FakeKeyTrustService();
      final service = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        keyTrustService: trust,
      );
      await service.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/w1_f8.redb');

      // Pertama kali: belum berubah.
      bridge.nextInitIdentityChanged = false;
      final ch1 = await service.ensurePeerSession(peerUserId: 'peer-bob');
      expect(ch1, isFalse);
      expect(trust.events, hasLength(1));
      expect(trust.events.last.changed, isFalse);

      // Identitas cached -> tidak fetch ulang.
      await service.fetchPeerIdentity('peer-bob');
      expect(transport.fetchPeerIdentityCalls, 0);

      // Peer ganti perangkat/identitas -> ensurePeerSession lapor berubah + trust flag changed=true.
      transport.peerIdentity = (
        x25519: List<int>.filled(32, 99),
        ed25519: List<int>.filled(32, 88),
      );
      bridge.nextInitIdentityChanged = true;
      final ch2 = await service.ensurePeerSession(peerUserId: 'peer-bob');
      expect(ch2, isTrue);
      expect(trust.events, hasLength(2));
      expect(trust.events.last.changed, isTrue);
      expect(trust.events.last.edFp, isNotNull);

      // refreshPeerIdentity membatalkan cache & fetch ulang dari server.
      final refreshed = await service.refreshPeerIdentity('peer-bob');
      expect(transport.fetchPeerIdentityCalls, 1);
      expect(refreshed?.x25519.first, 99);
    });

    test('F-9A: buffer Uint8List master key di-zeroize setelah ensureInitialized selesai',
        () async {
      final bridge = _Wave1Bridge();
      final service = ProtocolV2Service(
        bridge: bridge,
        transport: _Wave1Transport(),
      );
      await service.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/w1_f9.redb');
      final ref = bridge.capturedMasterKeyRef;
      expect(ref, isA<Uint8List>());
      expect(ref, hasLength(32));
      expect(ref!.every((b) => b == 0), isTrue);
    });

    test('Kontrak struktural SQL migrasi 166-168 (F-4, Blind Spot #1-#3, F-13)',
        () {
      final m166 = File(
        'supabase/migrations/166_protocol_v2_prekey_bundles_and_rate_limit.sql',
      ).readAsStringSync();
      final m167 = File(
        'supabase/migrations/167_protocol_v2_single_device_epoch.sql',
      ).readAsStringSync();
      final m168 = File(
        'supabase/migrations/168_protocol_v2_room_encryption_and_group_epoch.sql',
      ).readAsStringSync();

      // F-4: RLS & RPC relasi + blokir dua arah + chat_requests aktif
      expect(m166, contains('can_access_v2_peer_bundle'));
      expect(m166, contains('public.user_blocks'));
      expect(m166, contains('public.user_contacts'));
      expect(m166, contains('public.room_participants'));
      expect(m166, contains("cr.status IN ('pending', 'accepted')"));
      expect(m166.contains('USING (TRUE)'), isFalse);

      // Blind Spot #1: anti-rollback pasangan (device_epoch, bundle_serial)
      expect(m166, contains('p_device_epoch = v_existing_epoch AND p_bundle_serial < v_existing_serial'));
      expect(m167, contains('p_device_epoch = v_existing_epoch AND p_bundle_serial < v_existing_serial'));

      // Blind Spot #2: klaim OTK terikat device_id & cleanup perangkat lama
      expect(m166, contains('AND device_id = v_bundle.device_id'));
      expect(m166, contains('AND device_id <> p_device_id'));
      expect(m167, contains('AND device_id <> p_device_id'));

      // Blind Spot #3: protocol_v2_active pada user_devices & downgrade APK v2->v1
      expect(m167, contains('protocol_v2_active BOOLEAN NOT NULL DEFAULT FALSE'));
      expect(m167, contains('SET protocol_v2_active = FALSE'));
      expect(m167, contains('SET protocol_v2_active = TRUE'));

      // F-13: upgrade_room_encryption_v2 gerbang server lengkap
      expect(m168, contains('b.device_id = p.active_device_id'));
      expect(m168, contains('b.device_epoch = COALESCE(p.active_device_epoch, 1)'));
      expect(m168, contains('ud.is_active = TRUE'));
      expect(m168, contains('ud.protocol_v2_active = TRUE'));
    });
  });
}
