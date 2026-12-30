import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/storage/mekaar_secure_storage.dart';
import 'package:mekaar_chat/data/models/location_payload.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/repositories/device_repository.dart';
import 'package:mekaar_chat/data/services/app_lifecycle_grace_coordinator.dart';
import 'package:mekaar_chat/data/services/device_identity_service.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/data/services/local_storage_usage_service.dart';
import 'package:mekaar_chat/data/services/local_vault_database.dart';
import 'package:mekaar_chat/data/services/protocol_v2_control_events.dart';
import 'package:mekaar_chat/data/services/protocol_v2_decryption_coordinator.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/services/master_session_bootstrap.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/safety_number_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _W3Bridge implements ProtocolV2NativeBridge {
  final Set<String> stagedKeys = {};
  final List<String> events = [];
  final List<Map<String, dynamic>> ackPayloads = [];
  final Map<String, List<int>> decryptPayloadByMsgId = {};
  int activeOpenHandles = 0;
  int maxConcurrentLifecycleOps = 0;
  int _currentLifecycleOps = 0;
  int initCalls = 0;
  int closeCalls = 0;
  int refillCalls = 0;
  int markPublishedCalls = 0;
  Completer<void>? gateInit;
  Completer<void>? gateClose;
  String _accountId = 'u-bob';
  int _nextHandle = 1;

  void _enterLifecycle(String label) {
    _currentLifecycleOps++;
    if (_currentLifecycleOps > maxConcurrentLifecycleOps) {
      maxConcurrentLifecycleOps = _currentLifecycleOps;
    }
    events.add(label);
  }

  void _exitLifecycle() {
    _currentLifecycleOps--;
  }

  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async {
    _enterLifecycle('init-start');
    initCalls++;
    _accountId = userId;
    try {
      final gate = gateInit;
      if (gate != null) {
        await gate.future;
      }
      activeOpenHandles++;
      events.add('init-end');
      return BigInt.from(_nextHandle++);
    } finally {
      _exitLifecycle();
    }
  }

  @override
  Future<void> closeEngine({
    required BigInt handleId,
    required BigInt? masterKeySlotId,
  }) async {
    _enterLifecycle('close-start:$handleId');
    closeCalls++;
    try {
      final gate = gateClose;
      if (gate != null) {
        await gate.future;
      }
      if (activeOpenHandles > 0) activeOpenHandles--;
      events.add('close-end:$handleId');
    } finally {
      _exitLifecycle();
    }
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
          'x25519': List<int>.filled(32, 11),
          'ed25519': List<int>.filled(32, 12),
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
          'public_key': List<int>.filled(32, 5),
          'signature': List<int>.filled(64, 6),
        },
      ],
    });
  }

  @override
  Future<void> markPrekeysPublished({required BigInt handleId}) async {
    markPublishedCalls++;
    events.add('mark-published');
  }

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
    stagedKeys.add(
      PendingStagedEntry.buildDmKey(
        accountId: _accountId,
        peerUserId: peerUserId,
        roomId: roomId,
        messageId: messageId,
      ),
    );
    final custom = decryptPayloadByMsgId[messageId];
    if (custom != null) return custom;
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

class _W3Transport implements ProtocolV2RemoteTransport {
  @override
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  ) async =>
      const PeerBundleLookupResult(status: PeerBundleLookupStatus.notFound);
  final List<int> xBytes = List<int>.filled(32, 21);
  final List<int> edBytes = List<int>.filled(32, 22);
  bool offline = false;
  int epochCalls = 0;
  int publishCalls = 0;
  Completer<void>? gatePublish;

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
  Future<int> fetchActiveDeviceEpoch(String deviceId) async {
    epochCalls++;
    if (offline) throw const SocketException('offline');
    return 1;
  }

  @override
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String targetProfileId,
  ) async {
    if (offline) throw const SocketException('offline');
    return (x25519: xBytes, ed25519: edBytes);
  }

  @override
  Future<Map<String, dynamic>?> fetchPeerSignedIdentityBundle(
    String targetProfileId,
  ) async {
    if (offline) throw const SocketException('offline');
    return {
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
  }

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async {
    if (offline) throw const SocketException('offline');
    return {
      'olm_otk_count': 0,
      'bundle_serial': null,
    };
  }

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
  }) async {
    publishCalls++;
    final gate = gatePublish;
    if (gate != null) {
      await gate.future;
    }
  }

  @override
  Future<bool> upgradeRoomEncryptionV2(String roomId) async => true;
}

class _StubSupabaseService extends Fake implements SupabaseService {
  @override
  String? get currentUserId => 'u-bob';
}

class _StubChatRepoForLiveLoc extends Fake implements ChatRepository {
  Object? updateError;
  int updateCalls = 0;

  @override
  Future<void> updateMessageContent(String messageId, String newContent) async {
    updateCalls++;
    if (updateError != null) throw updateError!;
  }
}

class _FakePostgrestFilterBuilder<T> extends Fake
    implements PostgrestFilterBuilder<T> {
  final Future<T> _future;
  _FakePostgrestFilterBuilder(this._future);

  @override
  Future<R> then<R>(
    FutureOr<R> Function(T value) onValue, {
    Function? onError,
  }) =>
      _future.then(onValue, onError: onError);

  @override
  Future<T> catchError(
    Function onError, {
    bool Function(Object error)? test,
  }) =>
      _future.catchError(onError, test: test);

  @override
  Future<T> whenComplete(FutureOr<void> Function() action) =>
      _future.whenComplete(action);
}

class _FakeGoTrueClient extends Fake implements GoTrueClient {
  String? userId;
  _FakeGoTrueClient(this.userId);

  @override
  User? get currentUser => userId == null
      ? null
      : User(
          id: userId!,
          appMetadata: const {},
          userMetadata: const {},
          aud: 'authenticated',
          createdAt: '2026-12-30T00:00:00Z',
        );
}

class _FakeDeviceSupabaseClient extends Fake implements SupabaseClient {
  final _FakeGoTrueClient _auth;
  final List<Map<String, dynamic>> registerCalls = [];

  _FakeDeviceSupabaseClient(String? userId) : _auth = _FakeGoTrueClient(userId);

  @override
  GoTrueClient get auth => _auth;

  @override
  PostgrestFilterBuilder<T> rpc<T>(
    String fn, {
    Map<String, dynamic>? params,
    dynamic get = false,
  }) {
    if (fn == 'register_device_v2' && params != null) {
      registerCalls.add(Map<String, dynamic>.from(params));
      return _FakePostgrestFilterBuilder<T>(
        Future.value({'device_epoch': 2} as T),
      );
    }
    return _FakePostgrestFilterBuilder<T>(Future.value(null as T));
  }
}

class _FakeAuthSupabaseService extends Fake implements SupabaseService {
  @override
  String? get currentUserId => 'u-wipe';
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
      'ciphertext': base64Encode([1, 2, 3]),
    });

Future<Database> _openInMemoryMessagesDb() async {
  return databaseFactoryFfi.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(
      version: 12,
      onCreate: (db, _) async {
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
            reactions TEXT NOT NULL DEFAULT '{}',
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            is_encrypted INTEGER NOT NULL DEFAULT 0,
            encryption_version INTEGER NOT NULL DEFAULT 0,
            is_control_event INTEGER NOT NULL DEFAULT 0,
            is_forwarded INTEGER NOT NULL DEFAULT 0
          )
        ''');
        await db.execute('''
          CREATE TABLE pending_v2_control_events (
            control_message_id TEXT PRIMARY KEY,
            room_id TEXT NOT NULL,
            target_id TEXT NOT NULL,
            actor_user_id TEXT NOT NULL,
            raw_json TEXT NOT NULL,
            created_at_ms INTEGER NOT NULL
          )
        ''');
        await db.execute('''
          CREATE INDEX idx_pending_v2_ctrl_room_target
          ON pending_v2_control_events (room_id, target_id)
        ''');
      },
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    DeviceIdentityService.resetCache();
    AppLifecycleGraceCoordinator.instance.resetForTesting();
    ChatRepository.clearAllSessionCaches();
    LocalMessageDatabase.instance.setDatabaseForTest(null);
  });

  tearDown(() {
    AppLifecycleGraceCoordinator.instance.resetForTesting();
    LocalMessageDatabase.instance.setDatabaseForTest(null);
    ProtocolV2Service.instance.protocolV2EnabledOverride = null;
  });

  test(
    'test_wave3_edit_dan_live_location_durable_sebelum_ack_dan_tolak_basi_aktor_ruang',
    () async {
      final bridge = _W3Bridge();
      final transport = _W3Transport();
      final trust = E2eeKeyTrustService.forTesting(
        secureStorage: const FlutterSecureStorage(),
      );
      final v2 = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: const FlutterSecureStorage(),
        keyTrustService: trust,
      )..protocolV2EnabledOverride = true;
      final coord = ProtocolV2DecryptionCoordinator(service: v2);
      final tempDir = await Directory.systemTemp.createTemp('mekaar_w3c2_t1_');
      addTearDown(() async {
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });
      await v2.ensureInitialized(
        userId: 'u-bob',
        dbPath: '${tempDir.path}/bob.redb',
      );

      final t0 = DateTime.parse('2026-12-30T01:00:00Z');
      final t1 = DateTime.parse('2026-12-30T01:05:00Z');
      final t2 = DateTime.parse('2026-12-30T01:10:00Z');
      final stored = <String, Message>{
        'target-edit': Message(
          id: 'target-edit',
          roomId: 'room-1',
          senderId: 'u-alice',
          content: 'awal',
          type: MessageType.text,
          createdAt: t0,
          updatedAt: t1,
          editedAt: t1,
          isEncrypted: true,
          encryptionVersion: 2,
        ),
        'target-live': Message(
          id: 'target-live',
          roomId: 'room-1',
          senderId: 'u-alice',
          content: LocationPayload.formatLive(
            lat: -6.2,
            lng: 106.8,
            expiresAtUtc: t2,
            updatedAtUtc: t1,
          ),
          type: MessageType.location,
          createdAt: t0,
          updatedAt: t1,
          isEncrypted: true,
          encryptionVersion: 2,
        ),
      };
      var failSave = true;
      final repo = ChatRepository(_StubSupabaseService())
        ..protocolV2ServiceOverrideForTest = v2
        ..protocolV2CoordinatorOverrideForTest = coord
        ..loadLocalMessageOverrideForTest = (id) async {
          return stored[id];
        }
        ..saveLocalMessageOverrideForTest = (msg) async {
          if (failSave) {
            throw StateError('DISK_FULL');
          }
          stored[msg.id] = msg;
        };

      var hideCalls = 0;
      repo.hideMessageOverrideForTest = (messageId, {String? roomId}) async {
        hideCalls++;
      };

      // 1. Edit sah namun save lokal gagal -> ack ditahan, tidak di-hide di server, & pesan lama utuh.
      final validEditJson = V2AppendOnlyEnvelope.edit(
        targetMessageId: 'target-edit',
        newBody: 'edit-baru',
        editedAtMs: t2.millisecondsSinceEpoch,
      ).encodeJson();
      bridge.decryptPayloadByMsgId['ctrl-edit-fail'] =
          utf8.encode(validEditJson);

      final failRes = await repo.decryptAndHandleDirectMessage(
        roomId: 'room-1',
        msg: Message(
          id: 'ctrl-edit-fail',
          roomId: 'room-1',
          senderId: 'u-alice',
          content: _envelope(roomId: 'room-1', senderId: 'u-alice'),
          type: MessageType.system,
          isControlEvent: true,
          createdAt: t2,
          updatedAt: t2,
          isEncrypted: true,
          encryptionVersion: 2,
        ),
      );
      expect(failRes.isControl, isTrue);
      expect(failRes.handledByControl, isFalse);
      expect(failRes.shouldHidePermanently, isFalse);
      expect(failRes.isPermanentDecryptFailure, isFalse);
      expect(hideCalls, 0);
      expect(bridge.ackPayloads, isEmpty);
      expect(stored['target-edit']!.content, 'awal');

      // 2. Save berhasil -> edit monotonik diterapkan & ack terkirim.
      failSave = false;
      bridge.decryptPayloadByMsgId['ctrl-edit-ok'] = utf8.encode(validEditJson);
      await repo.decryptAndHandleDirectMessage(
        roomId: 'room-1',
        msg: Message(
          id: 'ctrl-edit-ok',
          roomId: 'room-1',
          senderId: 'u-alice',
          content: _envelope(roomId: 'room-1', senderId: 'u-alice'),
          type: MessageType.system,
          isControlEvent: true,
          createdAt: t2,
          updatedAt: t2,
          isEncrypted: true,
          encryptionVersion: 2,
        ),
      );
      expect(stored['target-edit']!.content, 'edit-baru');
      expect(
        bridge.ackPayloads.any((a) => a['message_id'] == 'ctrl-edit-ok'),
        isTrue,
      );

      // 3. Tolak event basi, aktor salah, dan ruang salah untuk edit & live_location.
      final staleEditJson = V2AppendOnlyEnvelope.edit(
        targetMessageId: 'target-edit',
        newBody: 'stale',
        editedAtMs: t1.millisecondsSinceEpoch,
      ).encodeJson();
      final wrongActorEditJson = V2AppendOnlyEnvelope.edit(
        targetMessageId: 'target-edit',
        newBody: 'spoof',
        editedAtMs: t2.add(const Duration(minutes: 1)).millisecondsSinceEpoch,
      ).encodeJson();
      final staleLiveJson = V2AppendOnlyEnvelope.liveLocationUpdate(
        sessionId: 'target-live',
        lat: -7.0,
        lng: 110.0,
        accuracyM: 5.0,
        expiresAtMs: t2.millisecondsSinceEpoch,
        updatedAtMs: t1.millisecondsSinceEpoch,
        isActive: true,
      ).encodeJson();
      final wrongRoomLiveJson = V2AppendOnlyEnvelope.liveLocationUpdate(
        sessionId: 'target-live',
        lat: -7.1,
        lng: 110.1,
        accuracyM: 5.0,
        expiresAtMs: t2.millisecondsSinceEpoch,
        updatedAtMs: t2.millisecondsSinceEpoch,
        isActive: true,
      ).encodeJson();
      final validLiveJson = V2AppendOnlyEnvelope.liveLocationUpdate(
        sessionId: 'target-live',
        lat: -6.3,
        lng: 106.9,
        accuracyM: 5.0,
        expiresAtMs: t2.millisecondsSinceEpoch,
        updatedAtMs: t2.millisecondsSinceEpoch,
        isActive: true,
      ).encodeJson();

      bridge.decryptPayloadByMsgId['c-stale-edit'] = utf8.encode(staleEditJson);
      bridge.decryptPayloadByMsgId['c-wrong-actor'] =
          utf8.encode(wrongActorEditJson);
      bridge.decryptPayloadByMsgId['c-wrong-room'] =
          utf8.encode(wrongRoomLiveJson);
      bridge.decryptPayloadByMsgId['c-stale-live'] = utf8.encode(staleLiveJson);
      bridge.decryptPayloadByMsgId['c-ok-live'] = utf8.encode(validLiveJson);

      Future<void> deliver(String id, String roomId, String senderId) =>
          repo.decryptAndHandleDirectMessage(
            roomId: roomId,
            msg: Message(
              id: id,
              roomId: roomId,
              senderId: senderId,
              content: _envelope(roomId: roomId, senderId: senderId),
              type: MessageType.system,
              isControlEvent: true,
              createdAt: t2,
              updatedAt: t2,
              isEncrypted: true,
              encryptionVersion: 2,
            ),
          );

      await deliver('c-stale-edit', 'room-1', 'u-alice');
      await deliver('c-wrong-actor', 'room-1', 'u-mallory');
      await deliver('c-wrong-room', 'room-other', 'u-alice');
      await deliver('c-stale-live', 'room-1', 'u-alice');

      expect(stored['target-edit']!.content, 'edit-baru');
      final unchangedLive = LocationPayload.tryParse(stored['target-live']!.content);
      expect(unchangedLive?.latitude, closeTo(-6.2, 0.0001));

      await deliver('c-ok-live', 'room-1', 'u-alice');
      final updatedLive = LocationPayload.tryParse(stored['target-live']!.content);
      expect(updatedLive?.latitude, closeTo(-6.3, 0.0001));
      expect(updatedLive?.longitude, closeTo(106.9, 0.0001));
    },
  );

  test(
    'test_wave3_interleaving_crash_sebelum_target_edit_ada',
    () async {
      final db = await _openInMemoryMessagesDb();
      addTearDown(db.close);
      LocalMessageDatabase.instance.setDatabaseForTest(db);

      final bridge = _W3Bridge();
      final transport = _W3Transport();
      final trust = E2eeKeyTrustService.forTesting(
        secureStorage: const FlutterSecureStorage(),
      );
      final v2 = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: const FlutterSecureStorage(),
        keyTrustService: trust,
      )..protocolV2EnabledOverride = true;
      final coord = ProtocolV2DecryptionCoordinator(service: v2);
      final tempDir = await Directory.systemTemp.createTemp('mekaar_w3c2_t2_');
      addTearDown(() async {
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });
      await v2.ensureInitialized(
        userId: 'u-bob',
        dbPath: '${tempDir.path}/bob.redb',
      );

      final t0 = DateTime.parse('2026-12-30T02:00:00Z');
      final t1 = DateTime.parse('2026-12-30T02:05:00Z');
      final editJson = V2AppendOnlyEnvelope.edit(
        targetMessageId: 'msg-target-1',
        newBody: 'teks-sesudah-edit-durable',
        editedAtMs: t1.millisecondsSinceEpoch,
      ).encodeJson();
      bridge.decryptPayloadByMsgId['ctrl-before-target'] =
          utf8.encode(editJson);
      bridge.decryptPayloadByMsgId['msg-target-1'] = utf8.encode('teks-awal');

      final repoBeforeCrash = ChatRepository(_StubSupabaseService())
        ..protocolV2ServiceOverrideForTest = v2
        ..protocolV2CoordinatorOverrideForTest = coord;

      // 1. Edit tiba sebelum target -> wajib durable di SQLite sebelum ack.
      await repoBeforeCrash.decryptAndHandleDirectMessage(
        roomId: 'room-crash',
        msg: Message(
          id: 'ctrl-before-target',
          roomId: 'room-crash',
          senderId: 'u-alice',
          content: _envelope(roomId: 'room-crash', senderId: 'u-alice'),
          type: MessageType.system,
          isControlEvent: true,
          createdAt: t1,
          updatedAt: t1,
          isEncrypted: true,
          encryptionVersion: 2,
        ),
      );
      final pendingRows = await LocalMessageDatabase.instance
          .getPendingV2ControlEventsForTarget(
        roomId: 'room-crash',
        targetId: 'msg-target-1',
      );
      expect(pendingRows.length, 1);
      expect(
        bridge.ackPayloads.any((a) => a['message_id'] == 'ctrl-before-target'),
        isTrue,
      );

      // 2. Simulasi crash proses: seluruh cache RAM dibersihkan, hanya SQLite tersisa.
      ChatRepository.clearAllSessionCaches();

      final repoAfterRestart = ChatRepository(_StubSupabaseService())
        ..protocolV2ServiceOverrideForTest = v2
        ..protocolV2CoordinatorOverrideForTest = coord;

      await repoAfterRestart.decryptAndHandleDirectMessage(
        roomId: 'room-crash',
        msg: Message(
          id: 'msg-target-1',
          roomId: 'room-crash',
          senderId: 'u-alice',
          content: _envelope(roomId: 'room-crash', senderId: 'u-alice'),
          type: MessageType.text,
          createdAt: t0,
          updatedAt: t0,
          isEncrypted: true,
          encryptionVersion: 2,
        ),
      );

      final persisted =
          await LocalMessageDatabase.instance.getMessage('msg-target-1');
      expect(persisted, isNotNull);
      expect(persisted!.content, 'teks-sesudah-edit-durable');
      expect(
        await LocalMessageDatabase.instance.getPendingV2ControlEventsForTarget(
          roomId: 'room-crash',
          targetId: 'msg-target-1',
        ),
        isEmpty,
      );
    },
  );

  test(
    'test_wave3_stop_live_location_flag_mati_gagal_terlihat_tidak_diam',
    () async {
      final fakeRepo = _StubChatRepoForLiveLoc()
        ..updateError = ProtocolV2DowngradeBlockedException(
          roomId: 'r-v2',
          peerUserId: 'u-peer',
          message: 'Room sudah Protokol v2; downgrade diam-diam ke v1 diblokir.',
        );
      final container = ProviderContainer(
        overrides: [
          chatRepositoryProvider.overrideWithValue(fakeRepo),
        ],
      );
      addTearDown(container.dispose);

      final actions = container.read(chatActionsProvider);
      final now = DateTime.parse('2026-12-30T03:00:00Z');
      final session = LiveLocationSessionState(
        roomId: 'r-v2',
        messageId: 'live-1',
        expiresAtUtc: now.add(const Duration(minutes: 15)),
        lastUpdatedAtUtc: now,
        latitude: -6.2,
        longitude: 106.8,
      );
      actions.setActiveLiveSessionForTesting(session);

      await expectLater(
        () => actions.stopLiveLocationShare(markEnded: true),
        throwsA(isA<ProtocolV2DowngradeBlockedException>()),
      );
      expect(actions.activeLiveSessionForTesting?.messageId, 'live-1');
      expect(container.read(activeLiveLocationProvider)?.messageId, 'live-1');

      await expectLater(
        () => actions.endLiveLocationMessage(
          messageId: 'live-legacy',
          latitude: -6.2,
          longitude: 106.8,
        ),
        throwsA(isA<ProtocolV2DowngradeBlockedException>()),
      );
      expect(fakeRepo.updateCalls, 2);
    },
  );

  test(
    'test_wave3_interleaving_publish_offline_ke_online_tanpa_duplikat',
    () async {
      final bridge = _W3Bridge();
      final transport = _W3Transport()..offline = true;
      final trust = E2eeKeyTrustService.forTesting(
        secureStorage: const FlutterSecureStorage(),
      );
      final v2 = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: const FlutterSecureStorage(),
        keyTrustService: trust,
      )..protocolV2EnabledOverride = true;
      final tempDir = await Directory.systemTemp.createTemp('mekaar_w3c2_t4_');
      addTearDown(() async {
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });

      await v2.tryBootstrapForCurrentUser(
        'u-bob',
        dbPathOverride: '${tempDir.path}/bob.redb',
      );
      expect(v2.isEngineReady, isTrue);
      expect(v2.needsNetworkPublishSync, isTrue);
      expect(transport.publishCalls, 0);

      // Jaringan pulih -> 3 pemanggilan konkuren berbagi 1 single-flight RPC.
      transport.offline = false;
      final gate = Completer<void>();
      transport.gatePublish = gate;
      final f1 = v2.syncPendingPublishWhenOnline('u-bob');
      final f2 = v2.syncPendingPublishWhenOnline('u-bob');
      final f3 = v2.syncPendingPublishWhenOnline('u-bob');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      gate.complete();
      final results = await Future.wait([f1, f2, f3]);

      expect(results, everyElement(isTrue));
      expect(transport.publishCalls, 1);
      expect(bridge.markPublishedCalls, 1);
      expect(v2.needsNetworkPublishSync, isFalse);

      // Pemanggilan berikutnya menjadi no-op.
      expect(await v2.syncPendingPublishWhenOnline('u-bob'), isFalse);
      expect(transport.publishCalls, 1);
    },
  );

  test(
    'test_wave3_interleaving_master_ke_guest_cache_preview_vault_tidak_bocor_dan_cloak_sebelum_cache',
    () async {
      final t0 = DateTime.parse('2026-12-30T04:00:00Z');
      var guestMode = false;
      var localLoadCalls = 0;
      var decryptCalls = 0;

      final repo = ChatRepository(_StubSupabaseService())
        ..guestCloakGuard = (roomId, otherUserId) =>
            guestMode && roomId == 'room-vault';

      final msg = Message(
        id: 'vault-msg-1',
        roomId: 'room-vault',
        senderId: 'u-secret',
        content: 'ciphertext-rahasia',
        type: MessageType.text,
        createdAt: t0,
        updatedAt: t0,
        isEncrypted: true,
        encryptionVersion: 1,
      );

      // Master memuat & mempopulasi cache preview.
      repo.setDecryptedCacheForTest(msg.id, 'Rahasia Master Vault');
      final masterRooms = await repo.parseInboxRpcResultForTest(
        rpcList: [
          {
            'id': 'room-vault',
            'roomType': 'normal',
            'isGroup': false,
            'otherUserId': 'u-secret',
            'name': 'Kontak Vault',
            'unreadCount': 1,
            'timestamp': t0.toIso8601String(),
            'lastMessage': {
              'id': msg.id,
              'senderId': msg.senderId,
              'content': msg.content,
              'msgType': 'text',
              'isEncrypted': true,
            },
          },
        ],
        userId: 'u-bob',
        resolveUnreadOverride: ({
          required String roomId,
          required int serverUnreadCount,
          required DateTime? lastMessageTime,
        }) async =>
            serverUnreadCount,
        loadLastLocalOverride: (_) async {
          localLoadCalls++;
          return null;
        },
        resolveLastMessageOverride: ({
          required String roomId,
          required bool isGroup,
          required Message contentSource,
          required Message? localMsg,
          required bool isUnreadFromOther,
        }) async {
          decryptCalls++;
          return 'BOCOR';
        },
      );
      expect(masterRooms.single['lastMessage'], 'Rahasia Master Vault');

      // Transisi Master -> Guest: bersihkan seluruh cache & aktifkan cloak.
      ChatRepository.clearAllSessionCaches();
      guestMode = true;
      localLoadCalls = 0;
      decryptCalls = 0;
      // Bahkan bila cache sengaja dipopulasi ulang, cloak tetap dicek LEBIH DULU.
      repo.setDecryptedCacheForTest(msg.id, 'Rahasia Tidak Boleh Muncul');

      final guestRooms = await repo.parseInboxRpcResultForTest(
        rpcList: [
          {
            'id': 'room-vault',
            'roomType': 'normal',
            'isGroup': false,
            'otherUserId': 'u-secret',
            'name': 'Kontak Vault',
            'unreadCount': 1,
            'timestamp': t0.toIso8601String(),
            'lastMessage': {
              'id': msg.id,
              'senderId': msg.senderId,
              'content': msg.content,
              'msgType': 'text',
              'isEncrypted': true,
            },
          },
        ],
        userId: 'u-bob',
        resolveUnreadOverride: ({
          required String roomId,
          required int serverUnreadCount,
          required DateTime? lastMessageTime,
        }) async =>
            serverUnreadCount,
        loadLastLocalOverride: (_) async {
          localLoadCalls++;
          return msg.copyWith(content: 'Rahasia DB');
        },
        resolveLastMessageOverride: ({
          required String roomId,
          required bool isGroup,
          required Message contentSource,
          required Message? localMsg,
          required bool isUnreadFromOther,
        }) async {
          decryptCalls++;
          return 'BOCOR';
        },
      );
      expect(guestRooms.single['lastMessage'], '🔒 Pesan baru');
      expect(localLoadCalls, 0);
      expect(decryptCalls, 0);

      final resolvedDirect = await repo.resolveLastMessageText(
        roomId: 'room-vault',
        isGroup: false,
        contentSource: msg,
        localMsg: null,
        isUnreadFromOther: false,
        otherUserId: 'u-secret',
      );
      expect(resolvedDirect, '🔒 Pesan terenkripsi');
    },
  );

  test(
    'test_wave3_interleaving_picker_grace_kedaluwarsa_di_tengah_await',
    () async {
      final order = <String>[];
      final pickerCompleter = Completer<String>();
      final coord = AppLifecycleGraceCoordinator.instance..resetForTesting();

      final pickerFuture = coord.runWithExternalFlow(
        () => pickerCompleter.future,
        graceDurationOverride: const Duration(milliseconds: 60),
        postReturnGrace: const Duration(seconds: 5),
      );

      // Pause terjadi selagi picker masih menunggu await.
      await coord.runSerializedTeardown(
        closeV2Session: () async => order.add('closeV2Session'),
        zeroizeAllKeys: () async => order.add('zeroizeAllKeys'),
        lockVault: () async => order.add('lockVault'),
      );
      expect(coord.hasScheduledGraceTimer, isTrue);
      expect(order, isEmpty);

      // Tunggu grace kedaluwarsa di tengah await picker.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(order, ['closeV2Session', 'zeroizeAllKeys', 'lockVault']);

      // Picker baru selesai sesudah teardown berjalan: grace tidak boleh terbuka ulang.
      pickerCompleter.complete('ok');
      expect(await pickerFuture, 'ok');
      expect(coord.isInGracePeriod, isFalse);

      // Skenario 2: resumed sebelum expiry membatalkan timer.
      order.clear();
      final picker2 = Completer<void>();
      final f2 = coord.runWithExternalFlow(
        () => picker2.future,
        graceDurationOverride: const Duration(milliseconds: 120),
      );
      await coord.runSerializedTeardown(
        closeV2Session: () async => order.add('closeV2Session'),
        zeroizeAllKeys: () async => order.add('zeroizeAllKeys'),
        lockVault: () async => order.add('lockVault'),
      );
      expect(coord.hasScheduledGraceTimer, isTrue);
      coord.onAppResumed();
      expect(coord.hasScheduledGraceTimer, isFalse);
      picker2.complete();
      await f2;
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(order, isEmpty);
    },
  );

  test(
    'test_wave3_interleaving_teardown_saat_bootstrap_berjalan_serial_tanpa_race',
    () async {
      final gateInit = Completer<void>();
      final bridge = _W3Bridge()..gateInit = gateInit;
      final transport = _W3Transport();
      final trust = E2eeKeyTrustService.forTesting(
        secureStorage: const FlutterSecureStorage(),
      );
      final v2 = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: const FlutterSecureStorage(),
        keyTrustService: trust,
      )..protocolV2EnabledOverride = true;
      final tempDir = await Directory.systemTemp.createTemp('mekaar_w3c2_t7_');
      addTearDown(() async {
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });

      final bootstrapFuture = v2.tryBootstrapForCurrentUser(
        'u-bob',
        dbPathOverride: '${tempDir.path}/bob.redb',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(bridge.initCalls, 1);

      // Teardown tiba ketika initEngine masih berlangsung.
      final closeFuture = v2.closeSession();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      // closeEngine belum boleh berjalan berbarengan dengan initEngine.
      expect(bridge.closeCalls, 0);

      gateInit.complete();
      await Future.wait([bootstrapFuture, closeFuture]);

      expect(bridge.maxConcurrentLifecycleOps, 1);
      expect(bridge.activeOpenHandles, 0);
      expect(v2.isEngineReady, isFalse);
      expect(transport.publishCalls, 0);
    },
  );

  test(
    'test_wave3_cold_unlock_drain_staged_dua_namespace',
    () async {
      final bridge = _W3Bridge();
      final transport = _W3Transport();
      final trust = E2eeKeyTrustService.forTesting(
        secureStorage: const FlutterSecureStorage(),
      );
      final v2 = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: const FlutterSecureStorage(),
        keyTrustService: trust,
      )..protocolV2EnabledOverride = true;
      final coord = ProtocolV2DecryptionCoordinator(service: v2);
      final tempDir = await Directory.systemTemp.createTemp('mekaar_w3c2_t8_');
      addTearDown(() async {
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });

      bridge.stagedKeys.addAll([
        PendingStagedEntry.buildDmKey(
          accountId: 'u-bob',
          peerUserId: 'u-alice',
          roomId: 'room-dm-1',
          messageId: 'same-msg-id',
        ),
        PendingStagedEntry.buildGroupKey(
          accountId: 'u-bob',
          groupId: 'room-grp-1',
          senderId: 'u-alice',
          messageId: 'same-msg-id',
        ),
      ]);

      final saved = <String>[];
      final repo = ChatRepository(_StubSupabaseService())
        ..protocolV2ServiceOverrideForTest = v2
        ..protocolV2CoordinatorOverrideForTest = coord
        ..saveLocalMessageOverrideForTest = (m) async => saved.add(m.roomId);

      final drained = await MasterSessionBootstrap.bootstrapV2AndRecoverStaged(
        userId: 'u-bob',
        isGuestMode: false,
        hiddenRoomIds: const {},
        chatRepository: repo,
        isStillUnlocked: () => true,
        v2Service: v2,
        dbPathOverride: '${tempDir.path}/bob.redb',
        fetchRowOverride: (entry) async => {
          'id': entry.messageId,
          'room_id': entry.namespace == V2StagedNamespace.dm
              ? entry.roomId
              : entry.groupId,
          'sender_id': entry.namespace == V2StagedNamespace.dm
              ? entry.peerUserId
              : entry.senderId,
          'content': _envelope(
            roomId: entry.namespace == V2StagedNamespace.dm
                ? entry.roomId
                : entry.groupId,
            senderId: entry.namespace == V2StagedNamespace.dm
                ? entry.peerUserId
                : entry.senderId,
          ),
          'msg_type': 'text',
          'is_encrypted': true,
          'encryption_version': 2,
          'created_at': '2026-12-30T04:00:00Z',
          'updated_at': '2026-12-30T04:00:00Z',
        },
        onGroupStagedOverride: (entry, row) async {
          saved.add(entry.groupId);
          await v2.ackStagedEntry(entry);
          return true;
        },
      );

      expect(drained, 2);
      expect(saved, containsAll(['room-dm-1', 'room-grp-1']));
      expect(bridge.stagedKeys, isEmpty);
      expect(
        bridge.ackPayloads.map((p) => p['namespace']).toSet(),
        equals({'dm', 'group'}),
      );
    },
  );

  testWidgets(
    'test_wave3_dialog_downgrade_ruang_terkunci_v2_jujur_tanpa_janji_kirim_v1',
    (tester) async {
      bool? dialogResult;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  dialogResult =
                      await SafetyNumberSheet.showDowngradeConfirmation(
                    context,
                    peerDisplayName: 'Alice',
                    isRoomLockedV2: true,
                  );
                },
                child: const Text('Buka Dialog'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Buka Dialog'));
      await tester.pumpAndSettle();

      expect(find.text('Ruang Terkunci Protokol v2'), findsOneWidget);
      expect(find.text('Kirim Berlabel v1'), findsNothing);
      expect(find.text('Mengerti'), findsOneWidget);

      await tester.tap(find.text('Mengerti'));
      await tester.pumpAndSettle();
      expect(dialogResult, isFalse);

      // Penjaga struktural Commit 1 & Commit 2.
      final chatScreenSrc =
          File('lib/features/chat/screens/chat_screen.dart').readAsStringSync();
      expect(chatScreenSrc, contains('isRoomLockedV2: true'));
      expect(chatScreenSrc, isNot(contains('Kirim ulang pesan setelah status')));

      final libFiles = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'));
      final allowOverwriteHits = <String>[];
      for (final file in libFiles) {
        final content = file.readAsStringSync();
        if (RegExp(r'allowSessionOverwrite:\s*true').hasMatch(content)) {
          allowOverwriteHits.add(file.path.replaceAll('\\', '/'));
        }
      }
      expect(
        allowOverwriteHits,
        equals(['lib/data/services/protocol_v2_service.dart']),
      );

      final v2Src = File('lib/data/services/protocol_v2_service.dart')
          .readAsStringSync();
      expect(v2Src, contains('Future<List<PendingStagedEntry>> listPendingStaged()'));
      expect(v2Src, contains('const bool kEnableProtocolV2 = bool.fromEnvironment('));
      expect(v2Src, contains('defaultValue: false'));
    },
  );

  test(
    'test_wave3_device_legacy_dan_fcm_tidak_warisi_id_lama',
    () async {
      // 1. Kunci legacy dihapus & tidak pernah diadopsi.
      SharedPreferences.setMockInitialValues({
        'mekaar_device_id': 'legacy-old-id',
      });
      FlutterSecureStorage.setMockInitialValues({
        'mekaar_device_id': 'legacy-old-id',
      });
      DeviceIdentityService.resetCache();

      final idFirst = await DeviceIdentityService.getDeviceId(forUserId: 'u-a');
      expect(idFirst, isNot('legacy-old-id'));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('mekaar_device_id'), isNull);
      expect(
        await MekaarSecureStorage.instance.read(key: 'mekaar_device_id'),
        isNull,
      );

      // 2. ID tanpa pemilik (unowned) dirotasi ketika forUserId diberikan.
      SharedPreferences.setMockInitialValues({
        'mekaar_persistent_device_id': 'unowned-old-id',
      });
      FlutterSecureStorage.setMockInitialValues({
        'mekaar_persistent_device_id': 'unowned-old-id',
      });
      DeviceIdentityService.resetCache();

      final idOwned = await DeviceIdentityService.getDeviceId(forUserId: 'u-b');
      expect(idOwned, isNot('unowned-old-id'));
      expect(await DeviceIdentityService.getOwnerUserId(), 'u-b');

      // 3. Ganti akun melalui DeviceRepository.registerDevice merotasi device_id.
      final fakeClient = _FakeDeviceSupabaseClient('u-c');
      final repo = DeviceRepository(fakeClient);
      await repo.registerDevice(fcmToken: 'fcm-c', forUserId: 'u-c');
      expect(fakeClient.registerCalls.length, 1);
      final registeredId = fakeClient.registerCalls.single['p_device_id'] as String;
      expect(registeredId, isNot(idOwned));
      expect(registeredId, isNot('unowned-old-id'));
      expect(await DeviceIdentityService.getOwnerUserId(), 'u-c');
    },
  );

  test(
    'test_wave3_wipe_dan_cache_fail_closed',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('mekaar_w3c2_t11_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async {
        if (call.method == 'getApplicationSupportDirectory' ||
            call.method == 'getTemporaryDirectory') {
          return tempDir.path;
        }
        return null;
      });
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });

      // 1. ProtocolV2Service.wipeLocalAccountData fail-closed bila file gagal dihapus.
      final redbFile = File('${tempDir.path}/protocol_v2_u_wipe.redb')
        ..writeAsStringSync('secret-redb');
      final walFile = File('${redbFile.path}-wal')
        ..writeAsStringSync('secret-wal');
      final trust = E2eeKeyTrustService.forTesting(
        secureStorage: const FlutterSecureStorage(),
      );
      final v2 = ProtocolV2Service(
        bridge: _W3Bridge(),
        transport: _W3Transport(),
        secureStorage: const FlutterSecureStorage(),
        keyTrustService: trust,
      )..deleteFileOverride = (file) async {
          if (file.path == walFile.path) {
            throw const FileSystemException('locked');
          }
          await file.delete();
        };

      await expectLater(
        () => v2.wipeLocalAccountData('u_wipe'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('WIPE_V2_INCOMPLETE'),
          ),
        ),
      );
      expect(redbFile.existsSync(), isFalse);
      expect(walFile.existsSync(), isTrue);

      // 2. LocalStorageUsageService.clearMediaCache fail-closed bila berkas gagal dihapus.
      final cacheFile = File('${tempDir.path}/decrypted_fail.jpg')
        ..writeAsStringSync('abc');
      final storageSvc = LocalStorageUsageService(
        tempDirProvider: () async => tempDir,
        shredFile: (_) async => throw const FileSystemException('shred failed'),
      );
      // Buat direktori dengan nama prefix agar File.delete gagal (atau list error).
      final failingListSvc = LocalStorageUsageService(
        tempDirProvider: () async => throw const FileSystemException('dir denied'),
      );
      await expectLater(
        () => failingListSvc.clearMediaCache(
          accountId: 'u_wipe',
          now: DateTime.parse('2026-12-30T05:00:00Z'),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('CACHE_WIPE_INCOMPLETE'),
          ),
        ),
      );
      expect(
        await failingListSvc.loadLastCleanedAt(accountId: 'u_wipe'),
        isNull,
      );
      // Pastikan fallback delete saat shredder throw tetap bekerja (selaras storage_settings_v2_test).
      expect(await storageSvc.clearMediaCache(accountId: 'u_wipe'), 1);
      expect(cacheFile.existsSync(), isFalse);

      // 3. AuthRepository wipe melaporkan kegagalan parsial sambil tetap memanggil signOut.
      final authRepo = AuthRepository(_FakeAuthSupabaseService());
      var signOutCalled = false;
      var msgDbCleared = false;
      await expectLater(
        () => authRepo.performCompleteLocalAccountWipeForTest(
          'u-wipe',
          wipeV2Override: (_) async => throw StateError('WIPE_V2_INCOMPLETE'),
          clearMediaCacheOverride: (_) async =>
              throw StateError('CACHE_WIPE_INCOMPLETE'),
          wipeVaultOverride: (uid) async => VaultWipeResult(
            userId: uid,
            deletedDbFiles: 0,
            deletedVaultFiles: 0,
            failedPaths: const ['/vault/locked.db'],
            secretsWipeFailed: false,
          ),
          clearMessageDbOverride: () async {
            msgDbCleared = true;
          },
          signOutOverride: () async {
            signOutCalled = true;
          },
        ),
        throwsA(
          isA<LocalAccountWipeIncompleteException>().having(
            (e) => e.failedSteps.join(','),
            'failedSteps',
            allOf(
              contains('protocol_v2'),
              contains('media_cache'),
              contains('vault_incomplete'),
            ),
          ),
        ),
      );
      expect(msgDbCleared, isTrue);
      expect(signOutCalled, isTrue);
    },
  );
}
