import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_decryption_coordinator.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/chat/widgets/safety_number_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Caveat1Bridge implements ProtocolV2NativeBridge {
  final Set<String> stagedKeys = {};
  final List<Map<String, dynamic>> ackPayloads = [];
  final List<Map<String, dynamic>> initRequests = [];
  final List<bool> initAllowIdentityFlags = [];
  final List<String> events = [];
  Completer<void>? gateFirstDecrypt;
  int decryptCalls = 0;
  String _accountId = 'u-bob';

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
      '11111 22222 33333 44444 55555 66666 77777 88888 99999 00000 12345 67890';

  @override
  Future<bool> initOutboundSession({
    required BigInt handleId,
    required String peerBundleJson,
    bool allowIdentityChange = false,
  }) async {
    initRequests.add(jsonDecode(peerBundleJson) as Map<String, dynamic>);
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
    decryptCalls++;
    events.add('decrypt-start:$messageId');
    final gate = gateFirstDecrypt;
    if (gate != null && decryptCalls == 1) {
      await gate.future;
    }
    final req = jsonDecode(envelopeJson) as Map<String, dynamic>;
    final roomId = req['expected_room_id'] as String;
    stagedKeys.add(
      PendingStagedEntry.buildDmKey(
        accountId: _accountId,
        peerUserId: peerUserId,
        roomId: roomId,
        messageId: messageId,
      ),
    );
    events.add('decrypt-end:$messageId');
    return utf8.encode('plain:$roomId:$messageId');
  }

  @override
  Future<bool> ackMessagePersisted({
    required BigInt handleId,
    required String messageId,
  }) async {
    final decoded = jsonDecode(messageId) as Map<String, dynamic>;
    ackPayloads.add(decoded);
    final ns = decoded['namespace'];
    final String key;
    if (ns == 'dm') {
      key = PendingStagedEntry.buildDmKey(
        accountId: _accountId,
        peerUserId: decoded['peer_user_id'] as String,
        roomId: decoded['room_id'] as String,
        messageId: decoded['message_id'] as String,
      );
    } else if (ns == 'group') {
      key = PendingStagedEntry.buildGroupKey(
        accountId: _accountId,
        groupId: decoded['group_id'] as String,
        senderId: decoded['sender_id'] as String,
        messageId: decoded['message_id'] as String,
      );
    } else {
      throw StateError('ACK_NAMESPACE_REQUIRED');
    }
    events.add('ack:$ns:${decoded['message_id']}');
    return stagedKeys.remove(key);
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

class _Caveat1Transport implements ProtocolV2RemoteTransport {
  @override
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  ) async =>
      const PeerBundleLookupResult(status: PeerBundleLookupStatus.notFound);
  List<int> xBytes = List<int>.filled(32, 21);
  List<int> edBytes = List<int>.filled(32, 22);

  @override
  Future<Map<String, dynamic>> claimPrekeyBundle(String targetProfileId) async => {
        'profile_id': targetProfileId,
        'device_id': 'dev-peer',
        'device_epoch': 1,
        'bundle_version': 2,
        'bundle_serial': 1,
        'identity_x25519': base64Encode(xBytes),
        'identity_ed25519': base64Encode(edBytes),
        'pq_pk': base64Encode(List<int>.filled(1184, 3)),
        'bundle_signature': base64Encode(List<int>.filled(64, 4)),
        'olm_otk': {
          'key_id': 'otk-1',
          'public_key': base64Encode(List<int>.filled(32, 5)),
          'signature': base64Encode(List<int>.filled(64, 6)),
        },
      };

  @override
  Future<int> fetchActiveDeviceEpoch(String deviceId) async => 1;

  @override
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String targetProfileId,
  ) async =>
      (x25519: xBytes, ed25519: edBytes);

  @override
  Future<Map<String, dynamic>?> fetchPeerSignedIdentityBundle(
    String targetProfileId,
  ) async =>
      {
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
  Future<bool> hasPeerBundle(String targetProfileId) async => true;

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
  Future<bool> upgradeRoomEncryptionV2(String roomId) async => true;
}

class _StubSupabaseService extends Fake implements SupabaseService {
  @override
  String? get currentUserId => 'u-bob';
}

String _envelope({required String roomId, required String senderId}) =>
    jsonEncode({
      'header': {
        'v': 2,
        'room_id': roomId,
        'sender_id': senderId,
        'pq_epoch': 1,
        'pq_ct': null,
        'pq_rekey_offer': null,
        'pq_ack_epoch': null,
        'olm_kind': 'normal',
      },
      'nonce': base64Encode(List<int>.filled(24, 9)),
      'ciphertext': base64Encode(List<int>.filled(16, 7)),
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('test_caveat1_staged_dm_dan_grup_message_id_sama_terdrain_keduanya_satu_pemulihan',
      () async {
    final bridge = _Caveat1Bridge();
    final transport = _Caveat1Transport();
    final trust = E2eeKeyTrustService.forTesting(
      secureStorage: const FlutterSecureStorage(),
    );
    final service = ProtocolV2Service(
      bridge: bridge,
      transport: transport,
      keyTrustService: trust,
    )..protocolV2EnabledOverride = true;
    await service.ensureInitialized(userId: 'u-bob', dbPath: '/tmp/c1_dup.redb');
    final coordinator = ProtocolV2DecryptionCoordinator(service: service);

    const dmRoomId = 'room:dm%1';
    const grpId = 'grp:1%25a';
    const sharedMsgId = 'shared-msg:42';

    final dmKey = PendingStagedEntry.buildDmKey(
      accountId: 'u-bob',
      peerUserId: 'peer:alice',
      roomId: dmRoomId,
      messageId: sharedMsgId,
    );
    final grpKey = PendingStagedEntry.buildGroupKey(
      accountId: 'u-bob',
      groupId: grpId,
      senderId: 'peer:charlie%1',
      messageId: sharedMsgId,
    );
    bridge.stagedKeys.addAll([dmKey, grpKey]);

    // Round-trip encode/decode dengan ':' dan '%' termasuk '%25' literal.
    final parsedDm = PendingStagedEntry.parse(dmKey);
    final parsedGrp = PendingStagedEntry.parse(grpKey);
    expect(parsedDm.namespace, V2StagedNamespace.dm);
    expect(parsedDm.peerUserId, 'peer:alice');
    expect(parsedDm.roomId, dmRoomId);
    expect(parsedDm.messageId, sharedMsgId);
    expect(parsedGrp.namespace, V2StagedNamespace.group);
    expect(parsedGrp.groupId, grpId);
    expect(parsedGrp.senderId, 'peer:charlie%1');
    expect(parsedGrp.messageId, sharedMsgId);

    final repo = ChatRepository(_StubSupabaseService())
      ..protocolV2ServiceOverrideForTest = service
      ..protocolV2CoordinatorOverrideForTest = coordinator
      ..loadLocalMessageOverrideForTest = ((_) async => null)
      ..saveLocalMessageOverrideForTest = ((_) async {});

    // 1. Tanpa onGroupStagedOverride (Gelombang 5 belum tersambung):
    //    entri DM pulih & ter-ack, sedangkan entri grup TIDAK salah masuk jalur DM dan TIDAK ter-ack.
    final nowIso = DateTime.utc(2026, 12, 30, 1, 0, 0).toIso8601String();
    final recoveredDmOnly = await repo.recoverStagedV2Messages(
      isGuestMode: false,
      currentUserIdOverride: 'u-bob',
      fetchRowOverride: (entry) async => {
        'id': entry.messageId,
        'room_id': entry.roomId,
        'sender_id': entry.peerUserId,
        'content': _envelope(roomId: entry.roomId, senderId: entry.peerUserId),
        'msg_type': 'text',
        'is_encrypted': true,
        'encryption_version': 2,
        'created_at': nowIso,
        'updated_at': nowIso,
      },
    );
    expect(recoveredDmOnly, 1);
    expect(bridge.stagedKeys, [grpKey]);
    expect(bridge.ackPayloads.single['namespace'], 'dm');

    // 2. Masukkan kembali DM lalu jalankan satu pemulihan penuh dua namespace:
    //    keduanya ter-drain & di-ack tepat kunci namespace masing-masing dalam satu panggilan.
    bridge.stagedKeys.add(dmKey);
    bridge.ackPayloads.clear();
    final seenOrder = <String>[];
    final recoveredBoth = await repo.recoverStagedV2Messages(
      isGuestMode: false,
      currentUserIdOverride: 'u-bob',
      fetchRowOverride: (entry) async => {
        'id': entry.messageId,
        'room_id': entry.namespace == V2StagedNamespace.dm
            ? entry.roomId
            : entry.groupId,
        'sender_id': entry.namespace == V2StagedNamespace.dm
            ? entry.peerUserId
            : entry.senderId,
        'content': entry.namespace == V2StagedNamespace.dm
            ? _envelope(roomId: entry.roomId, senderId: entry.peerUserId)
            : '{"v":1,"gid":"$grpId"}',
        'msg_type': 'text',
        'is_encrypted': true,
        'encryption_version': 2,
        'created_at': nowIso,
        'updated_at': nowIso,
      },
      onGroupStagedOverride: (entry, row) async {
        seenOrder.add('grp:${entry.groupId}:${entry.messageId}');
        await service.ackStagedEntry(entry);
        return true;
      },
    );
    expect(recoveredBoth, 2);
    expect(seenOrder, ['grp:$grpId:$sharedMsgId']);
    expect(bridge.stagedKeys, isEmpty);
    expect(bridge.ackPayloads.map((p) => p['namespace']).toSet(), {'dm', 'group'});

    // 3. Row dengan room_id tidak cocok dengan namespace staging ditolak fail-closed (tidak ack).
    bridge.stagedKeys.add(dmKey);
    bridge.ackPayloads.clear();
    final mismatched = await repo.recoverStagedV2Messages(
      isGuestMode: false,
      currentUserIdOverride: 'u-bob',
      fetchRowOverride: (entry) async => {
        'id': entry.messageId,
        'room_id': 'room-lain',
        'sender_id': entry.peerUserId,
        'content': _envelope(roomId: 'room-lain', senderId: entry.peerUserId),
        'msg_type': 'text',
        'is_encrypted': true,
        'encryption_version': 2,
        'created_at': nowIso,
        'updated_at': nowIso,
      },
    );
    expect(mismatched, 0);
    expect(bridge.stagedKeys, [dmKey]);
    expect(bridge.ackPayloads, isEmpty);
  });

  test('test_caveat1_interleaving_drain_bersamaan_pesan_masuk_message_id_sama',
      () async {
    final bridge = _Caveat1Bridge();
    final transport = _Caveat1Transport();
    final trust = E2eeKeyTrustService.forTesting(
      secureStorage: const FlutterSecureStorage(),
    );
    final service = ProtocolV2Service(
      bridge: bridge,
      transport: transport,
      keyTrustService: trust,
    )..protocolV2EnabledOverride = true;
    await service.ensureInitialized(userId: 'u-bob', dbPath: '/tmp/c1_il.redb');
    final coordinator = ProtocolV2DecryptionCoordinator(service: service);

    final dmKey = PendingStagedEntry.buildDmKey(
      accountId: 'u-bob',
      peerUserId: 'peer-alice',
      roomId: 'room-1',
      messageId: 'race-m1',
    );
    bridge.stagedKeys.add(dmKey);
    bridge.gateFirstDecrypt = Completer<void>();

    final persisted = <String, String>{};
    final now = DateTime.utc(2026, 12, 30, 1, 0, 0);
    final incomingMsg = Message(
      id: 'race-m1',
      roomId: 'room-1',
      senderId: 'peer-alice',
      content: _envelope(roomId: 'room-1', senderId: 'peer-alice'),
      type: MessageType.text,
      isEncrypted: true,
      encryptionVersion: 2,
      createdAt: now,
      updatedAt: now,
    );

    final repo = ChatRepository(_StubSupabaseService())
      ..protocolV2ServiceOverrideForTest = service
      ..protocolV2CoordinatorOverrideForTest = coordinator
      ..loadLocalMessageOverrideForTest = ((id) async {
        final text = persisted[id];
        return text == null ? null : incomingMsg.copyWith(content: text);
      })
      ..saveLocalMessageOverrideForTest = ((m) async {
        persisted[m.id] = m.content;
      });

    var drainCallbackRuns = 0;
    final drain1 = coordinator.drainPendingStaged(
      onPendingStaged: (entry) async {
        drainCallbackRuns++;
        final res = await repo.decryptAndHandleDirectMessage(
          roomId: entry.roomId,
          msg: incomingMsg,
          currentUserId: 'u-bob',
        );
        expect(res.isUndecryptable, isFalse);
      },
    );
    final drain2 = coordinator.drainPendingStaged(
      onPendingStaged: (entry) async {
        drainCallbackRuns++;
      },
    );
    final liveIncoming = repo.decryptAndHandleDirectMessage(
      roomId: 'room-1',
      msg: incomingMsg,
      currentUserId: 'u-bob',
    );

    await Future<void>.delayed(const Duration(milliseconds: 20));
    bridge.gateFirstDecrypt!.complete();

    final results = await Future.wait([drain1, drain2, liveIncoming]);
    // Drain kedua melewatkan rawKey in-flight sehingga tidak memproses ganda.
    expect(drainCallbackRuns, 1);
    expect(results[0], 1);
    expect(results[1], 0);
    expect((results[2] as DirectMessageDecryptResult).content, 'plain:room-1:race-m1');
    // Hanya 1 dekripsi Rust karena panggilan live menemukan cache lokal di dalam lock serial.
    expect(bridge.decryptCalls, 1);
    expect(bridge.stagedKeys, isEmpty);
  });

  test('test_caveat1_list_pending_staged_menolak_id_polos_tanpa_namespace',
      () async {
    final bridge = _Caveat1Bridge()..stagedKeys.add('plain-msg-id');
    final service = ProtocolV2Service(
      bridge: bridge,
      transport: _Caveat1Transport(),
    )..protocolV2EnabledOverride = true;
    await service.ensureInitialized(userId: 'u-bob', dbPath: '/tmp/c1_bare.redb');

    await expectLater(
      service.listPendingStaged,
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('STAGED_NAMESPACE_REQUIRED'),
        ),
      ),
    );
    expect(
      () => PendingStagedEntry.parse('dm:u-bob::room-1:m1'),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => PendingStagedEntry.parse('unknown:u-bob:p:r:m1'),
      throwsA(isA<FormatException>()),
    );
  });

  testWidgets('test_caveat1_konsen_timpa_sesi_ditolak_pengguna_sesi_lama_utuh',
      (tester) async {
    final bridge = _Caveat1Bridge();
    final transport = _Caveat1Transport();
    final trust = E2eeKeyTrustService.forTesting(
      secureStorage: const FlutterSecureStorage(),
    );
    final service = ProtocolV2Service(
      bridge: bridge,
      transport: transport,
      keyTrustService: trust,
    )..protocolV2EnabledOverride = true;
    await service.ensureInitialized(userId: 'u-bob', dbPath: '/tmp/c1_ow.redb');

    late BuildContext hostContext;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) {
              hostContext = ctx;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );

    // 1. Pengguna mengetuk 'Batal' -> sesi lama utuh, 0 panggilan initOutboundSession.
    final declineFuture = service.overwritePeerSessionWithExplicitConsent(
      peerUserId: 'peer-alice',
      requestExplicitUserConsent: () =>
          SafetyNumberSheet.showSessionOverwriteConfirmation(
        hostContext,
        peerDisplayName: 'Alice',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Atur Ulang Sesi Enkripsi?'), findsOneWidget);
    expect(find.text('Timpa Sesi'), findsOneWidget);
    await tester.tap(find.text('Batal'));
    await tester.pumpAndSettle();
    expect(await declineFuture, SessionOverwriteConsentOutcome.declinedByUser);
    expect(bridge.initRequests, isEmpty);

    // 2. Pengguna mengetuk 'Timpa Sesi' -> allow_session_overwrite=true, allowIdentityChange=false.
    final acceptFuture = service.overwritePeerSessionWithExplicitConsent(
      peerUserId: 'peer-alice',
      requestExplicitUserConsent: () =>
          SafetyNumberSheet.showSessionOverwriteConfirmation(
        hostContext,
        peerDisplayName: 'Alice',
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Timpa Sesi'));
    await tester.pumpAndSettle();
    expect(await acceptFuture, SessionOverwriteConsentOutcome.overwritten);
    expect(bridge.initRequests, hasLength(1));
    expect(bridge.initRequests.single['allow_session_overwrite'], isTrue);
    expect(bridge.initAllowIdentityFlags.single, isFalse);
  });

  test('test_caveat1_interleaving_konfirmasi_timpa_sesi_tiba_sesudah_timeout',
      () async {
    final bridge = _Caveat1Bridge();
    final service = ProtocolV2Service(
      bridge: bridge,
      transport: _Caveat1Transport(),
      keyTrustService: E2eeKeyTrustService.forTesting(
        secureStorage: const FlutterSecureStorage(),
      ),
    )..protocolV2EnabledOverride = true;
    await service.ensureInitialized(userId: 'u-bob', dbPath: '/tmp/c1_to.redb');

    final lateConsent = Completer<bool>();
    final outcome = await service.overwritePeerSessionWithExplicitConsent(
      peerUserId: 'peer-alice',
      consentTimeout: const Duration(milliseconds: 25),
      requestExplicitUserConsent: () => lateConsent.future,
    );
    expect(outcome, SessionOverwriteConsentOutcome.timedOut);

    // Konfirmasi terlambat tiba true sesudah timeout -> wajib diabaikan.
    lateConsent.complete(true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(bridge.initRequests, isEmpty);
  });

  test('test_caveat1_matriks_konsen_dart_identitas_dan_timpa_sesi', () async {
    final bridge = _Caveat1Bridge();
    final transport = _Caveat1Transport();
    final trust = E2eeKeyTrustService.forTesting(
      secureStorage: const FlutterSecureStorage(),
    );
    final service = ProtocolV2Service(
      bridge: bridge,
      transport: transport,
      keyTrustService: trust,
    )..protocolV2EnabledOverride = true;
    await service.ensureInitialized(userId: 'u-bob', dbPath: '/tmp/c1_mtx.redb');

    final origXFp = E2eeService.getPublicKeyFingerprint(
      base64Encode(transport.xBytes),
    );
    final origEdFp = E2eeService.getPublicKeyFingerprint(
      base64Encode(transport.edBytes),
    );
    await trust.markVerified(
      ownerUserId: 'u-bob',
      peerUserId: 'peer-verified',
      currentFingerprint: origXFp,
      currentEd25519Fingerprint: origEdFp,
      namespace: KeyTrustNamespace.v2,
    );

    // Identitas sama + konsen timpa -> sukses dengan allowIdentityChange=false.
    final sameOk = await service.overwritePeerSessionWithExplicitConsent(
      peerUserId: 'peer-verified',
      requestExplicitUserConsent: () async => true,
    );
    expect(sameOk, SessionOverwriteConsentOutcome.overwritten);
    expect(bridge.initAllowIdentityFlags.last, isFalse);
    expect(bridge.initRequests.last['allow_session_overwrite'], isTrue);

    // Identitas terverifikasi berubah + konsen timpa -> WAJIB dibekukan (forceAcceptVerifiedChange=false).
    transport.xBytes = List<int>.filled(32, 91);
    transport.edBytes = List<int>.filled(32, 92);
    await expectLater(
      () => service.overwritePeerSessionWithExplicitConsent(
        peerUserId: 'peer-verified',
        requestExplicitUserConsent: () async => true,
      ),
      throwsA(isA<ProtocolV2IdentityFreezeException>()),
    );
    expect(service.isPeerFrozen('peer-verified'), isTrue);
    expect(bridge.initRequests, hasLength(1));
  });

  test('test_caveat1_penjaga_struktural_grep_konsen_dan_namespace', () {
    expect(kEnableProtocolV2, isFalse);

    // 1. Tepat 1 kemunculan allowSessionOverwrite: true di seluruh lib/, hanya di
    //    dalam overwritePeerSessionWithExplicitConsent di belakang guard consent & timeout.
    final libDir = Directory('lib');
    final hits = <String>[];
    for (final entity in libDir.listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final src = entity.readAsStringSync();
      if (src.contains('allowSessionOverwrite: true')) {
        final count =
            'allowSessionOverwrite: true'.allMatches(src).length;
        for (var i = 0; i < count; i++) {
          hits.add(entity.path.replaceAll('\\', '/'));
        }
      }
    }
    expect(hits, hasLength(1));
    expect(hits.single, endsWith('lib/data/services/protocol_v2_service.dart'));

    final svcSrc = File('lib/data/services/protocol_v2_service.dart').readAsStringSync();
    final owStart = svcSrc.indexOf('overwritePeerSessionWithExplicitConsent({');
    expect(owStart, greaterThan(0));
    final owBody = svcSrc.substring(owStart, owStart + 1100);
    expect(owBody, contains('if (timedOut)'));
    expect(owBody, contains('if (!confirmed)'));
    expect(owBody, contains('forceAcceptVerifiedChange: false'));
    expect(owBody, contains('allowSessionOverwrite: true'));

    // 2. Pemanggil UI nyata terhubung ke dialog konfirmasi timpa sesi terpisah.
    final chatScreenSrc =
        File('lib/features/chat/screens/chat_screen.dart').readAsStringSync();
    final contactSettingsSrc = File(
      'lib/features/chat/screens/contact_settings_screen.dart',
    ).readAsStringSync();
    expect(chatScreenSrc, contains('showSessionOverwriteConfirmation'));
    expect(contactSettingsSrc, contains('showSessionOverwriteConfirmation'));
    expect(chatScreenSrc, contains('overwritePeerSessionWithExplicitConsent'));
    expect(
      contactSettingsSrc,
      contains('overwritePeerSessionWithExplicitConsent'),
    );

    // 3. Rust list_pending_staged_messages tidak lagi memakai list_staged_message_ids.
    final engineSrc = File('rust/src/protocol_v2/engine.rs').readAsStringSync();
    final storeSrc = File('rust/src/protocol_v2/store.rs').readAsStringSync();
    final listFnIdx = engineSrc.indexOf('pub fn list_pending_staged_messages');
    final listFnSlice = engineSrc.substring(listFnIdx, listFnIdx + 120);
    expect(listFnSlice, contains('self.store.list_staged_keys()'));
    expect(listFnSlice, isNot(contains('list_staged_message_ids')));
    expect(storeSrc, isNot(contains('list_staged_message_ids')));
    expect(storeSrc, isNot(contains('staging_message_id')));
  });
}
