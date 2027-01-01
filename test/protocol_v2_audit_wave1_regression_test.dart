import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_decryption_coordinator.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Wave1Bridge implements ProtocolV2NativeBridge {
  int? lastExportDeviceEpoch;
  String? lastRefillDeviceId;
  int markPublishedCalls = 0;
  bool nextNeedsFallbackRotation = false;
  int rotateFallbackCalls = 0;
  int resetPeerSessionCalls = 0;
  Object? nextDecryptError;
  bool nextInitIdentityChanged = false;
  List<int>? capturedMasterKeyRef;
  Map<String, dynamic>? lastPeerBundleJson;
  int initOutboundCalls = 0;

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
      'olm_fallback_key': {
        'key_id': 'fb:real-1',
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
  Future<bool> needsFallbackRotation({required BigInt handleId}) async =>
      nextNeedsFallbackRotation;

  @override
  Future<String> rotateFallbackKeyJson({
    required BigInt handleId,
    required String deviceId,
  }) async {
    rotateFallbackCalls++;
    nextNeedsFallbackRotation = false;
    return jsonEncode({
      'key_id': 'fb:rotated-$rotateFallbackCalls',
      'public_key': List<int>.filled(32, 14),
      'signature': List<int>.filled(64, 15),
    });
  }

  @override
  Future<bool> resetPeerSession({
    required BigInt handleId,
    required String peerUserId,
  }) async {
    resetPeerSessionCalls++;
    return true;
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
  }) async {
    final err = nextDecryptError;
    if (err != null) {
      nextDecryptError = null;
      throw err;
    }
    return plaintextBytes('ok');
  }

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

class _Wave1Transport implements ProtocolV2RemoteTransport {
  @override
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  ) async =>
      const PeerBundleLookupResult(status: PeerBundleLookupStatus.notFound);
  int activeEpoch = 1;
  bool shouldFailPublish = false;
  List<Map<String, String>>? lastPublishedOtks;
  Map<String, String>? lastPublishedFallback;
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
    Map<String, String>? olmFallback,
  }) async {
    if (shouldFailPublish) {
      throw StateError('RPC publish gagal (simulasi)');
    }
    lastPublishedEpoch = deviceEpoch;
    lastPublishedOtks = olmOtks;
    lastPublishedFallback = olmFallback;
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
  Future<Map<String, dynamic>?> fetchPeerSignedIdentityBundle(
    String targetProfileId,
  ) async {
    fetchPeerIdentityCalls++;
    return {
      'profile_id': targetProfileId,
      'device_id': 'dev-peer',
      'device_epoch': 2,
      'bundle_version': 2,
      'bundle_serial': 1,
      'identity_x25519': base64Encode(peerIdentity.x25519),
      'identity_ed25519': base64Encode(peerIdentity.ed25519),
      'pq_pk': base64Encode(List<int>.filled(1184, 3)),
      'bundle_signature': base64Encode(List<int>.filled(64, 4)),
    };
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
  final Set<String> verifiedPeers = {};
  final Set<String> acknowledgedPeers = {};
  final List<({String peer, String fp, String? edFp, bool changed})> events =
      [];

  @override
  Future<PeerKeyEvaluation> evaluatePeerFingerprint({
    required String ownerUserId,
    required String peerUserId,
    required String currentFingerprint,
    String? currentEd25519Fingerprint,
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) async {
    final prev = lastSeenByPeer[peerUserId];
    final isVerified = verifiedPeers.contains(peerUserId);
    final changed = prev != null && prev != currentFingerprint;
    final acked = acknowledgedPeers.contains(peerUserId);
    if (!changed) {
      lastSeenByPeer[peerUserId] = currentFingerprint;
    }
    events.add((
      peer: peerUserId,
      fp: currentFingerprint,
      edFp: currentEd25519Fingerprint,
      changed: changed,
    ));
    final status = changed
        ? (isVerified
            ? PeerKeyTrustStatus.changedFromVerified
            : PeerKeyTrustStatus.changedFromUnverified)
        : (isVerified
            ? PeerKeyTrustStatus.verified
            : PeerKeyTrustStatus.unverified);
    return PeerKeyEvaluation(
      status: status,
      currentFingerprint: currentFingerprint,
      previousFingerprint: prev,
      shouldShowBanner: changed && !acked,
      currentEd25519Fingerprint: currentEd25519Fingerprint,
    );
  }

  @override
  Future<void> acknowledgeKeyChange({
    required String ownerUserId,
    required String peerUserId,
    required String currentFingerprint,
    String? currentEd25519Fingerprint,
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) async {
    acknowledgedPeers.add(peerUserId);
    lastSeenByPeer[peerUserId] = currentFingerprint;
    verifiedPeers.remove(peerUserId);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues(<String, Object>{});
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

    test('Kontrak struktural SQL migrasi 172-174 (F-4, Blind Spot #1-#3, F-13)',
        () {
      final m166 = File(
        'supabase/migrations/172_protocol_v2_prekey_bundles_and_rate_limit.sql',
      ).readAsStringSync();
      final m167 = File(
        'supabase/migrations/173_protocol_v2_single_device_epoch.sql',
      ).readAsStringSync();
      final m168 = File(
        'supabase/migrations/174_protocol_v2_room_encryption_and_group_epoch.sql',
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

      // 2A: last-resort Olm fallback key pada migrasi 166 & 167
      expect(m166, contains('olm_fallback_key_id'));
      expect(m166, contains('olm_fallback_public_key'));
      expect(m166, contains('olm_fallback_signature'));
      expect(m166, contains('p_olm_fallback'));
      expect(m166, contains("'used_fallback'"));
      expect(m167, contains('p_olm_fallback'));
    });

    test('Addendum F-8 (1B): kontak verified berubah identitas dibekukan penuh, sedangkan TOFU tidak membekukan kirim',
        () async {
      final bridge = _Wave1Bridge();
      final transport = _Wave1Transport();
      final trust = _FakeKeyTrustService();
      final service = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        keyTrustService: trust,
      );
      await service.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/w1_1b.redb');

      // 1. Kontak TOFU (unverified): perubahan tidak membekukan kirim.
      await service.ensurePeerSession(peerUserId: 'peer-tofu');
      transport.peerIdentity = (
        x25519: List<int>.filled(32, 42),
        ed25519: List<int>.filled(32, 43),
      );
      await service.ensurePeerSession(peerUserId: 'peer-tofu');
      expect(service.isPeerFrozen('peer-tofu'), isFalse);

      // 2. Kontak verified: perubahan wajib membekukan kirim & menahan initOutboundSession.
      transport.peerIdentity = (
        x25519: List<int>.filled(32, 10),
        ed25519: List<int>.filled(32, 11),
      );
      await service.ensurePeerSession(peerUserId: 'peer-ver');
      trust.verifiedPeers.add('peer-ver');
      final initBefore = bridge.initOutboundCalls;

      transport.peerIdentity = (
        x25519: List<int>.filled(32, 77),
        ed25519: List<int>.filled(32, 78),
      );
      await expectLater(
        () => service.ensurePeerSession(peerUserId: 'peer-ver'),
        throwsA(isA<ProtocolV2IdentityFreezeException>()),
      );
      expect(bridge.initOutboundCalls, initBefore);
      expect(service.isPeerFrozen('peer-ver'), isTrue);
      await expectLater(
        () => service.encryptDirectMessage(
          peerUserId: 'peer-ver',
          roomId: 'room-1',
          plaintext: utf8.encode('blocked'),
        ),
        throwsA(isA<ProtocolV2IdentityFreezeException>()),
      );

      // Setelah pengguna menyetujui perubahan, pembekuan dicabut & sesi baru jalan.
      await service.acceptVerifiedPeerIdentityChange('peer-ver');
      expect(service.isPeerFrozen('peer-ver'), isFalse);
      final ct = await service.encryptDirectMessage(
        peerUserId: 'peer-ver',
        roomId: 'room-1',
        plaintext: utf8.encode('allowed'),
      );
      expect(ct, '{"v":2}');
    });

    test('Addendum 2A: publishAndRefillPrekeys mengirim olmFallback dan ensurePeerSession mencatat used_fallback',
        () async {
      final bridge = _Wave1Bridge();
      final transport = _Wave1Transport();
      final service = ProtocolV2Service(bridge: bridge, transport: transport);
      await service.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/w1_2a.redb');

      await service.publishAndRefillPrekeys(deviceId: 'dev-a', deviceEpoch: 1);
      expect(transport.lastPublishedFallback, isNotNull);
      expect(transport.lastPublishedFallback!['key_id'], 'fb:real-1');
      expect(transport.lastPublishedFallback!['signature'], isNotEmpty);

      transport.nextClaimResponse = {
        'profile_id': 'peer-fb',
        'device_id': 'dev-fb',
        'device_epoch': 1,
        'bundle_version': 2,
        'bundle_serial': 1,
        'identity_x25519': base64Encode(List<int>.filled(32, 1)),
        'identity_ed25519': base64Encode(List<int>.filled(32, 2)),
        'used_fallback': true,
        'olm_otk': {
          'key_id': 'fb:peer-1',
          'public_key': base64Encode(List<int>.filled(32, 20)),
          'signature': base64Encode(List<int>.filled(64, 21)),
          'is_fallback': true,
        },
        'pq_pk': base64Encode(List<int>.filled(1184, 22)),
        'bundle_signature': base64Encode(List<int>.filled(64, 23)),
      };
      await service.ensurePeerSession(peerUserId: 'peer-fb');
      expect(service.didPeerUseFallbackPrekey('peer-fb'), isTrue);

      transport.nextClaimResponse = null;
      await service.ensurePeerSession(peerUserId: 'peer-fb');
      expect(service.didPeerUseFallbackPrekey('peer-fb'), isFalse);
    });

    test('Addendum bootstrap UI: kegagalan bootstrapSession masuk state failed dan pulih lewat retryBootstrap',
        () async {
      final bridge = _Wave1Bridge();
      final transport = _Wave1Transport()..shouldFailPublish = true;
      final service = ProtocolV2Service(bridge: bridge, transport: transport)
        ..protocolV2EnabledOverride = true;

      await expectLater(
        () => service.bootstrapSession(
          userId: 'u-alice',
          dbPath: '/tmp/w1_boot.redb',
          deviceId: 'dev-a',
          deviceEpoch: 1,
        ),
        throwsA(isA<StateError>()),
      );
      expect(service.bootstrapStateNotifier.value.hasFailed, isTrue);

      transport.shouldFailPublish = false;
      final recovered = await service.retryBootstrap();
      expect(recovered, isTrue);
      expect(service.bootstrapStateNotifier.value.isReady, isTrue);
    });

    test('Addendum F-5A & 9A: dokumen desain memuat koreksi jujur epoch 1/2 dan batas at-rest master key',
        () {
      final design = File('docs/PROTOCOL_V2_PQC_RATCHET_DESIGN.md')
          .readAsStringSync();
      expect(design, contains('5A'));
      expect(design, contains('9A'));
      expect(design, contains('epoch ≥ 2'));
      expect(design, contains('flutter_secure_storage'));
      expect(design, contains('last-resort Olm fallback key'));
      expect(design, contains('Catatan pembaruan rev6'));
    });

    test('Koreksi 1: isolasi namespace trust v1 vs v2 memakai E2eeKeyTrustService nyata',
        () async {
      final realTrust = E2eeKeyTrustService.forTesting(
        secureStorage: const FlutterSecureStorage(),
      );
      final bridge = _Wave1Bridge();
      final transport = _Wave1Transport();
      final service = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        keyTrustService: realTrust,
      );
      await service.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/ns.redb');

      final v1Fp = E2eeService.getPublicKeyFingerprint(
        base64Encode(List<int>.filled(32, 55)),
      );
      await realTrust.markVerified(
        ownerUserId: 'u-alice',
        peerUserId: 'peer-bob',
        currentFingerprint: v1Fp,
        namespace: KeyTrustNamespace.v1,
      );

      // Handshake v2 dengan kunci berbeda tidak boleh salah membekukan kontak verified v1.
      transport.peerIdentity = (
        x25519: List<int>.filled(32, 11),
        ed25519: List<int>.filled(32, 12),
      );
      await service.ensurePeerSession(peerUserId: 'peer-bob');
      expect(service.isPeerFrozen('peer-bob'), isFalse);

      // Catatan v1 wajib tetap verified.
      final v1After = await realTrust.evaluatePeerFingerprint(
        ownerUserId: 'u-alice',
        peerUserId: 'peer-bob',
        currentFingerprint: v1Fp,
        namespace: KeyTrustNamespace.v1,
      );
      expect(v1After.isVerified, isTrue);

      // Verifikasi di v2 lalu ganti kunci v2 -> baru membekukan kirim v2 tanpa merusak v1.
      final v2Fp = E2eeService.getPublicKeyFingerprint(
        base64Encode(transport.peerIdentity.x25519),
      );
      await realTrust.markVerified(
        ownerUserId: 'u-alice',
        peerUserId: 'peer-bob',
        currentFingerprint: v2Fp,
        namespace: KeyTrustNamespace.v2,
      );
      transport.peerIdentity = (
        x25519: List<int>.filled(32, 99),
        ed25519: List<int>.filled(32, 98),
      );
      await expectLater(
        () => service.ensurePeerSession(peerUserId: 'peer-bob'),
        throwsA(isA<ProtocolV2IdentityFreezeException>()),
      );
      expect(service.isPeerFrozen('peer-bob'), isTrue);

      final v1StillVerified = await realTrust.evaluatePeerFingerprint(
        ownerUserId: 'u-alice',
        peerUserId: 'peer-bob',
        currentFingerprint: v1Fp,
        namespace: KeyTrustNamespace.v1,
      );
      expect(v1StillVerified.isVerified, isTrue);
    });

    test('Koreksi 5: koordinator otomatis merotasi & mem-publish fallback pasca-dekripsi',
        () async {
      final bridge = _Wave1Bridge();
      final transport = _Wave1Transport();
      final service = ProtocolV2Service(bridge: bridge, transport: transport);
      await service.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/rot.redb');
      await service.publishAndRefillPrekeys(deviceId: 'dev-a', deviceEpoch: 2);
      final beforeMark = bridge.markPublishedCalls;

      bridge.nextNeedsFallbackRotation = true;
      final coordinator = ProtocolV2DecryptionCoordinator(service: service);
      await coordinator.decryptAndPersistDirect(
        messageId: 'm-fb-in',
        peerUserId: 'peer-bob',
        peerX25519: List<int>.filled(32, 1),
        peerEd25519: List<int>.filled(32, 2),
        envelopeJson: '{"v":2}',
        expectedRoomId: 'room-1',
        expectedSenderId: 'peer-bob',
        persistLocal: (_) async {},
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(bridge.rotateFallbackCalls, 1);
      expect(bridge.markPublishedCalls, beforeMark + 1);
      expect(transport.lastPublishedEpoch, 2);
    });

    test('Koreksi 6 (3A): pesan masuk identitas baru pada kontak verified membekukan lalu pulih via resetPeerSession',
        () async {
      final bridge = _Wave1Bridge();
      final transport = _Wave1Transport();
      final trust = _FakeKeyTrustService();
      final service = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        keyTrustService: trust,
      );
      await service.ensureInitialized(userId: 'u-alice', dbPath: '/tmp/inb.redb');

      await service.ensurePeerSession(peerUserId: 'peer-bob');
      trust.verifiedPeers.add('peer-bob');

      bridge.nextDecryptError = Exception(
        'PEER_IDENTITY_CHANGED: Identitas lawan tidak cocok dengan sesi aktif',
      );
      await expectLater(
        () => service.decryptDirectEnvelope(
          messageId: 'm-new-dev',
          peerUserId: 'peer-bob',
          peerX25519: List<int>.filled(32, 77),
          peerEd25519: List<int>.filled(32, 78),
          envelopeJson: '{"v":2}',
          expectedRoomId: 'room-1',
          expectedSenderId: 'peer-bob',
        ),
        throwsException,
      );
      expect(service.isPeerFrozen('peer-bob'), isTrue);

      transport.peerIdentity = (
        x25519: List<int>.filled(32, 77),
        ed25519: List<int>.filled(32, 78),
      );
      await service.acceptVerifiedPeerIdentityChange('peer-bob');
      expect(bridge.resetPeerSessionCalls, 1);
      expect(service.isPeerFrozen('peer-bob'), isFalse);
    });

    test('Koreksi 3 (1A): checklist memakai alur Supabase CLI & migrasi 172-175',
        () {
      final checklist = File('docs/PROTOCOL_V2_PHASE5_FIELD_TEST_CHECKLIST.md')
          .readAsStringSync();
      expect(checklist, contains('supabase migration list'));
      expect(checklist, contains('supabase migration repair --status applied 170'));
      expect(checklist, contains('supabase migration repair --status applied 171'));
      expect(checklist, contains('supabase db push'));
      expect(checklist, contains('172_protocol_v2_prekey_bundles_and_rate_limit.sql'));
      expect(checklist, contains('173_protocol_v2_single_device_epoch.sql'));
      expect(checklist, contains('174_protocol_v2_room_encryption_and_group_epoch.sql'));
      expect(checklist, contains('175_protocol_v2_inbox_and_push_control_filter.sql'));
    });

    test('Migrasi 176: memastikan kolom signature OTK, device_epoch, dan indeks device_id pada tabel lama',
        () {
      final m176 = File(
        'supabase/migrations/176_protocol_v2_ensure_otk_signature_and_index.sql',
      ).readAsStringSync();
      expect(m176, contains('ADD COLUMN IF NOT EXISTS signature'));
      expect(m176, contains('ADD COLUMN IF NOT EXISTS device_epoch'));
      expect(m176, contains('CREATE INDEX idx_v2_otk_available'));
    });

    test('Migrasi 177: upgrade_room_encryption_v2 & bump_group_epoch tanpa chat_rooms.updated_at',
        () {
      final m177 = File(
        'supabase/migrations/177_protocol_v2_fix_chat_rooms_rpc_updated_at.sql',
      ).readAsStringSync();
      expect(m177, contains('public.upgrade_room_encryption_v2'));
      expect(m177, contains('public.bump_group_epoch'));
      expect(m177, contains('ud.protocol_v2_active = TRUE'));
      expect(m177.contains('updated_at = NOW()'), isFalse);
    });
  });
}
