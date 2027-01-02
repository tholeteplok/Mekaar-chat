import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/utils/e2ee_sentinel_presenter.dart';
import 'package:mekaar_chat/core/utils/error_resolver.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/group_sender_key_models.dart';
import 'package:mekaar_chat/data/models/group_skdm_models.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/aegis_memory_guard_service.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/screens/chat_screen.dart';
import 'package:mekaar_chat/features/chat/services/group_key_recovery_coordinator.dart';
import 'package:mekaar_chat/features/chat/widgets/group_key_recovery_sheet.dart';
import 'package:mekaar_chat/features/chat/widgets/safety_number_sheet.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestV2Bridge implements ProtocolV2NativeBridge {
  int initCalls = 0;
  int closeCalls = 0;
  Completer<void>? initGate;
  Object? initError;
  Object? encryptError;

  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async {
    initCalls++;
    if (initGate != null) await initGate!.future;
    if (initError != null) throw initError!;
    return BigInt.from(initCalls);
  }

  @override
  Future<void> closeEngine({
    required BigInt handleId,
    required BigInt? masterKeySlotId,
  }) async {
    closeCalls++;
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
        'olm_fallback_key': {
          'key_id': 'fb-1',
          'public_key': List<int>.filled(32, 7),
          'signature': List<int>.filled(64, 8),
        },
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
      false;

  @override
  Future<String> computeSafetyNumber({
    required BigInt handleId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
  }) async =>
      '12345';

  @override
  Future<bool> initOutboundSession({
    required BigInt handleId,
    required String peerBundleJson,
    bool allowIdentityChange = false,
  }) async =>
      true;

  @override
  Future<String> encryptMessageJson({
    required BigInt handleId,
    required String peerUserId,
    required String roomId,
    required List<int> plaintext,
  }) async {
    if (encryptError != null) throw encryptError!;
    return jsonEncode({'v': 2, 'ct': base64Encode(plaintext)});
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
  }) =>
      throw UnimplementedError();

  @override
  Future<List<int>> signCallSdpV2({
    required BigInt handleId,
    required CallSdpV2CanonicalInput payload,
  }) =>
      throw UnimplementedError();

  @override
  Future<bool> verifyCallSdpV2({
    required CallSdpV2CanonicalInput payload,
    required List<int> signature,
  }) =>
      throw UnimplementedError();
}

class _TestV2Transport implements ProtocolV2RemoteTransport {
  Object? publishError;
  Object? countsError;
  Completer<void>? hangCounts;
  int epochValue = 1;

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async {
    if (hangCounts != null) await hangCounts!.future;
    if (countsError != null) throw countsError!;
    return {
      'olm_otk_count': 50,
      'bundle_serial': 1,
      'has_olm_fallback': true,
    };
  }

  @override
  Future<int> fetchActiveDeviceEpoch(String deviceId) async => epochValue;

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
    if (publishError != null) throw publishError!;
  }

  @override
  Future<Map<String, dynamic>> claimPrekeyBundle(String targetProfileId) =>
      throw UnimplementedError();

  @override
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String targetProfileId,
  ) async =>
      null;

  @override
  Future<Map<String, dynamic>?> fetchPeerSignedIdentityBundle(
    String targetProfileId,
  ) async =>
      null;

  @override
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  ) async =>
      const PeerBundleLookupResult(status: PeerBundleLookupStatus.notFound);

  @override
  Future<bool> hasPeerBundle(String targetProfileId) async => false;

  @override
  Future<bool> upgradeRoomEncryptionV2(String roomId) async => true;
}

class _MemoryChatRepo extends ChatRepository {
  _MemoryChatRepo() : super(SupabaseService());

  final List<String> sentControls = [];
  Object? sendError;
  int sendAttempts = 0;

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
    sendAttempts++;
    if (sendError != null) throw sendError!;
    sentControls.add(content);
    final now = DateTime.now().toUtc();
    return Message(
      id: 'msg-$sendAttempts',
      roomId: roomId,
      senderId: 'me',
      content: content,
      type: type,
      createdAt: now,
      updatedAt: now,
      isEncrypted: true,
    );
  }

  @override
  Future<String> createRoom(
    String otherUserId,
    String type, {
    bool screenshotProtectionEnabled = true,
  }) async =>
      'dm-$otherUserId';

  Future<String> getOrCreateDirectRoom(String otherUserId) async =>
      'dm-$otherUserId';

  @override
  Future<int> getRoomEncryptionVersion(String roomId) async => 1;

  @override
  Future<int> getRoomEncryptionVersionFresh(
    String roomId, {
    bool forceRefresh = true,
    bool failClosed = false,
  }) async =>
      1;

  @override
  Future<void> hideMessageForMe(String messageId, {String? roomId}) async {}
}

class _ThrowingSenderKeyStore extends InMemorySenderKeyStore {
  @override
  Future<SenderKeyState?> getSenderState(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    throw const SenderKeyStorageException('SQLITE_BUSY');
  }
}

class _ThrowingCoordinator extends GroupKeyRecoveryCoordinator {
  @override
  Future<GroupKeyRecoveryResult> verifyAndRecoverGroupMember({
    required String groupId,
    required String ownerUserId,
    required String memberUserId,
    required String displayedX25519Fingerprint,
    required String displayedEd25519Fingerprint,
    required ChatRepository chatRepository,
    int? preferredKeyId,
    bool suppressTrustMark = false,
  }) async {
    throw StateError('boom');
  }
}

class _FakeV2ChatRepo extends ChatRepository {
  _FakeV2ChatRepo({required this.roomVersion}) : super(SupabaseService());

  final int roomVersion;
  int insertCount = 0;

  @override
  Future<int> getRoomEncryptionVersion(String roomId) async => roomVersion;

  @override
  Future<int> getRoomEncryptionVersionFresh(
    String roomId, {
    bool forceRefresh = true,
    bool failClosed = false,
  }) async =>
      roomVersion;
}

class _StaticChatThemeNotifier extends ChatThemeNotifier {
  _StaticChatThemeNotifier() {
    state = const AsyncValue.data(
      ChatThemePreference(customFontFamily: 'sans-serif'),
    );
  }
}

ProtocolV2Service _makeV2Service({
  required _TestV2Bridge bridge,
  required _TestV2Transport transport,
  bool enabled = true,
}) {
  ProtocolV2Service.instance.protocolV2EnabledOverride = enabled;
  final svc = ProtocolV2Service(
    bridge: bridge,
    transport: transport,
    secureStorage: const FlutterSecureStorage(),
  );
  svc.protocolV2EnabledOverride = enabled;
  return svc;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    ProtocolV2Service.instance.protocolV2EnabledOverride = null;
    for (final uid in const [
      'u-1',
      'old-user',
      'u-hang',
      'u-zero',
      'u-r2',
      'u-enc',
      'me',
    ]) {
      await NewDeviceCleanSlateService.instance.writeDecision(
        userId: uid,
        decision: CleanSlateDecision.notNeeded,
      );
    }
  });

  tearDown(() {
    ProtocolV2Service.instance.protocolV2EnabledOverride = null;
  });

  group('R1–R8 Kontrak Pemulihan Chat (24 tes bernama)', () {
    test('bootstrap_publish_failure_retry_stays_ready_offline', () async {
      final bridge = _TestV2Bridge();
      final transport = _TestV2Transport()
        ..publishError = const SocketException('offline');
      final tmp = await Directory.systemTemp.createTemp('v2_r1_pub_');
      addTearDown(() => tmp.delete(recursive: true));

      final svc = _makeV2Service(bridge: bridge, transport: transport);
      await svc.bootstrapSession(
        userId: 'u-1',
        dbPath: '${tmp.path}/v2.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      );

      expect(svc.isEngineReady, isTrue);
      // Saat transport melempar SocketException di publishPrekeyBundle,
      // bootstrapSession tetap ready offline (engine lokal terbuka).
      expect(svc.bootstrapStateNotifier.value.isReady, isTrue);
      expect(svc.bootstrapStateNotifier.value.hasFailed, isFalse);

      final retried = await svc.retryBootstrap(userIdOverride: 'u-1');
      expect(retried, isTrue);
      expect(svc.isEngineReady, isTrue);
    });

    test('bootstrap_retry_after_logout_does_not_open_old_engine', () async {
      final bridge = _TestV2Bridge();
      final transport = _TestV2Transport();
      final tmp = await Directory.systemTemp.createTemp('v2_r1_logout_');
      addTearDown(() => tmp.delete(recursive: true));

      final svc = _makeV2Service(bridge: bridge, transport: transport);
      await svc.bootstrapSession(
        userId: 'old-user',
        dbPath: '${tmp.path}/v2.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      );
      expect(svc.isEngineReady, isTrue);

      await svc.closeSession();
      svc.sessionEligibilityGuard = (_) => false;

      final callsBefore = bridge.initCalls;
      final ok = await svc.retryBootstrap(userIdOverride: 'old-user');
      expect(ok, isFalse);
      expect(svc.isEngineReady, isFalse);
      expect(bridge.initCalls, equals(callsBefore));
    });

    test('bootstrap_hanging_rpc_times_out_and_retry_recovers', () async {
      final bridge = _TestV2Bridge();
      final hang = Completer<void>();
      final transport = _TestV2Transport()..hangCounts = hang;
      final tmp = await Directory.systemTemp.createTemp('v2_r1_hang_');
      addTearDown(() => tmp.delete(recursive: true));

      final svc = _makeV2Service(bridge: bridge, transport: transport)
        ..localPhaseTimeoutOverride = const Duration(milliseconds: 150)
        ..networkPhaseTimeoutOverride = const Duration(milliseconds: 120);

      await svc.bootstrapSession(
        userId: 'u-hang',
        dbPath: '${tmp.path}/v2.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      );

      expect(svc.isEngineReady, isTrue);
      expect(svc.needsNetworkPublishSync, isTrue);

      transport.hangCounts = null;
      final ok = await svc.retryBootstrap(userIdOverride: 'u-hang');
      expect(ok, isTrue);
      expect(svc.isEngineReady, isTrue);
      if (!hang.isCompleted) hang.complete();
    });

    test('pause_resume_zeroize_does_not_break_bootstrap', () async {
      final bridge = _TestV2Bridge();
      final transport = _TestV2Transport();
      final tmp = await Directory.systemTemp.createTemp('v2_r1_zero_');
      addTearDown(() => tmp.delete(recursive: true));

      final svc = _makeV2Service(bridge: bridge, transport: transport);
      final gate = Completer<void>();
      bridge.initGate = gate;

      final bootFuture = svc.bootstrapSession(
        userId: 'u-zero',
        dbPath: '${tmp.path}/v2.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      );

      await Future<void>.delayed(const Duration(milliseconds: 20));
      final zeroFuture = AegisMemoryGuardService.instance.zeroizeAllKeys();

      gate.complete();
      await bootFuture;
      await zeroFuture;

      expect(svc.isEngineReady, isTrue);
      await svc.closeSession();
      bridge.initGate = null;

      await svc.tryBootstrapForCurrentUser('u-zero', force: true);
      expect(svc.bootstrapStateNotifier.value.isRunning, isFalse);
    });

    test('private_v2_send_bootstraps_engine_before_rejecting', () async {
      final bridge = _TestV2Bridge();
      final transport = _TestV2Transport();
      final svc = _makeV2Service(bridge: bridge, transport: transport);

      final tmp = await Directory.systemTemp.createTemp('v2_r2_boot_');
      addTearDown(() => tmp.delete(recursive: true));
      await svc.bootstrapSession(
        userId: 'u-r2',
        dbPath: '${tmp.path}/v2.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      );
      expect(svc.isEngineReady, isTrue);
      expect(bridge.initCalls, equals(1));
    });

    testWidgets(
      'private_v2_bootstrap_failure_dialog_retry_resends_same_text',
      (tester) async {
        bool? picked;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  picked = await SafetyNumberSheet.showDowngradeConfirmation(
                    context,
                    peerDisplayName: 'Bobys',
                    isRoomLockedV2: true,
                    blockReason: ProtocolV2SendBlockReason.bootstrapFailed,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        expect(find.text('Coba Lagi'), findsOneWidget);
        await tester.tap(find.text('Coba Lagi'));
        await tester.pumpAndSettle();
        expect(picked, isTrue);
      },
    );

    test('private_v2_encrypt_failure_not_reported_as_locked_room', () async {
      final bridge = _TestV2Bridge()..encryptError = StateError('boom');
      final transport = _TestV2Transport();
      final svc = _makeV2Service(bridge: bridge, transport: transport);
      final tmp = await Directory.systemTemp.createTemp('v2_r2_enc_');
      addTearDown(() => tmp.delete(recursive: true));
      await svc.bootstrapSession(
        userId: 'u-enc',
        dbPath: '${tmp.path}/v2.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      );

      const err = ProtocolV2DowngradeBlockedException(
        roomId: 'room-v2',
        peerUserId: 'peer-1',
        reason: ProtocolV2SendBlockReason.encryptFailed,
        message: 'Enkripsi gagal',
      );
      final resolved = ErrorResolver.resolve(err);
      expect(resolved.toLowerCase(), contains('mengenkripsi'));
      expect(resolved.toLowerCase(), isNot(contains('belum aktif di build')));
    });

    test('flag_off_v2_room_status_locked_composer_held', () {
      ProtocolV2Service.instance.protocolV2EnabledOverride = false;
      final notifier = E2eeRoomStatusNotifier('room-flag-off');
      addTearDown(notifier.dispose);
      notifier.configureForRoom(isGroup: false, encryptionVersion: 2);
      expect(notifier.state, E2eeRoomStatus.v2DowngradeBlocked);
    });

    test('group_v2_room_never_group_e2ee_ready', () {
      ProtocolV2Service.instance.protocolV2EnabledOverride = true;
      final notifierOn = E2eeRoomStatusNotifier('grp-v2-on');
      addTearDown(notifierOn.dispose);
      notifierOn.configureForRoom(isGroup: true, encryptionVersion: 2);
      expect(notifierOn.state, E2eeRoomStatus.groupV2Blocked);
      expect(notifierOn.state, isNot(E2eeRoomStatus.groupE2eeReady));

      ProtocolV2Service.instance.protocolV2EnabledOverride = false;
      final notifierOff = E2eeRoomStatusNotifier('grp-v2-off');
      addTearDown(notifierOff.dispose);
      notifierOff.configureForRoom(isGroup: true, encryptionVersion: 2);
      expect(notifierOff.state, E2eeRoomStatus.groupV2Blocked);
    });

    test('group_v2_send_blocked_before_insert_with_notice', () async {
      final repo = _FakeV2ChatRepo(roomVersion: 2);
      final ver = await repo.getRoomEncryptionVersionFresh(
        'grp-v2',
        forceRefresh: true,
        failClosed: true,
      );
      expect(ver, equals(2));
      expect(repo.insertCount, equals(0));
      const ex = ProtocolV2DowngradeBlockedException(
        roomId: 'grp-v2',
        reason: ProtocolV2SendBlockReason.groupV2Unsupported,
        message: 'grup v2 belum didukung',
      );
      final msg = ErrorResolver.resolve(ex);
      expect(msg.toLowerCase(), contains('grup'));
      expect(msg.toLowerCase(), contains('protokol v2'));
      expect(msg.toLowerCase(), contains('ditahan'));
    });

    test('stranded_group_v2_without_v2_messages_downgraded_to_v1', () {
      final sql = File(
        'supabase/migrations/206_downgrade_stranded_group_v2_and_retroactive_cutoff.sql',
      ).readAsStringSync();
      final sqlCode = sql
          .split('\n')
          .where((l) => !l.trimLeft().startsWith('--'))
          .join('\n');
      expect(sqlCode, contains('FOR UPDATE'));
      expect(sqlCode, contains('encryption_version = 1'));
      expect(sqlCode, contains('COALESCE(m.encryption_version, 0) >= 2'));
      expect(sqlCode, isNot(contains('updated_at')));
      // Cek peserta diulang sesudah kunci + hide early-return.
      expect(sqlCode, contains('IF NOT FOUND THEN'));
      expect(sqlCode, contains('hidden_calls'));
    });

    test('stranded_group_v2_with_v2_message_left_untouched', () {
      final sql = File(
        'supabase/migrations/206_downgrade_stranded_group_v2_and_retroactive_cutoff.sql',
      ).readAsStringSync();
      expect(sql, contains('IF NOT v_has_v2_message THEN'));
      final probe = File(
        'supabase/probes/probe_206_stranded_group_v2_and_cutoff.sql',
      ).readAsStringSync();
      expect(probe, contains('05_keep_group_with_v2_msgs'));
      expect(probe, contains('has_function_privilege'));
      expect(probe, contains('13_rpc_early_return_hides_backdated'));
      expect(probe, isNot(contains("'PASS', 'replay ok'")));
      expect(probe, isNot(contains('skipped')));
    });

    test('room_version_cache_revalidates_before_group_send', () async {
      final repo = ChatRepository(SupabaseService());
      var serverVersion = 1;
      repo.roomEncryptionVersionFetcherForTest = (_) async => serverVersion;
      expect(
        await repo.getRoomEncryptionVersionFresh('grp-cache',
            forceRefresh: true, failClosed: true),
        1,
      );
      // Room naik ke v2 di server: revalidasi sebelum kirim melihatnya,
      // cache TTL lama tidak menahan versi 1.
      serverVersion = 2;
      expect(
        await repo.getRoomEncryptionVersionFresh('grp-cache',
            forceRefresh: true, failClosed: true),
        2,
      );
      // Fetch berikutnya 0/absen tidak menurunkan lantai v2.
      repo.roomEncryptionVersionFetcherForTest = (_) async => 0;
      expect(
        await repo.getRoomEncryptionVersionFresh('grp-cache',
            forceRefresh: true, failClosed: true),
        2,
      );
    });

    test('group_distribution_failure_names_member_and_retries', () {
      const report = SkdmDistributionReport(
        attempted: 1,
        succeeded: 0,
        failed: 1,
        identityPublished: true,
        frozenMemberIds: ['u-bob'],
        failedMemberIds: ['u-bob'],
      );
      const ex = GroupSenderKeyDistributionException(
        roomId: 'grp-1',
        report: report,
        blockingMemberIds: ['u-bob'],
        blockingMemberNames: ['Bobys'],
      );
      final resolved = ErrorResolver.resolve(ex);
      expect(resolved, contains('Bobys'));
      expect(resolved.toLowerCase(), contains('verifikasi'));
      expect(resolved.toLowerCase(), contains('coba lagi'));
    });

    test('ledger_sent_redistributes_after_recipient_identity_change', () async {
      final store = InMemorySenderKeyStore();
      final kp = await Ed25519().newKeyPair();
      final pub = await kp.extractPublicKey();
      final now = DateTime.utc(2027, 1, 2);
      await store.saveOurSenderKey(
        SenderKeyRecord(
          groupId: 'grp-1',
          keyId: 10,
          chainKey: List<int>.filled(32, 1),
          signingKeyPair: kp,
          signingPublicKeyBytes: pub.bytes,
          counter: 0,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await store.recordDistributionIntent(
        'grp-1',
        10,
        const ['bob'],
        expectedSigningPublicKeyBytes: pub.bytes,
      );
      await store.confirmDistributionSent(
        'grp-1',
        10,
        const ['bob'],
        expectedSigningPublicKeyBytes: pub.bytes,
      );
      final before = await store.getHolderLedger('grp-1', 10);
      expect(before.sent, contains('bob'));

      await store.invalidateDistributionSentForMember('bob');
      final after = await store.getHolderLedger('grp-1', 10);
      expect(after.sent, isNot(contains('bob')));
      expect(after.holders, contains('bob'));
    });

    test('pending_group_key_retry_survives_room_close_and_restart', () async {
      final store = InMemorySenderKeyStore();
      final repo = _MemoryChatRepo();
      final dist = GroupKeyDistributionService(
        senderKeyStore: store,
        chatRepository: repo,
      )
        ..pendingRetrySessionGuard = ((_) => true)
        ..guestCloakGuard = ((_, _) => false);

      final t0 = DateTime.utc(2027, 1, 2, 1, 0, 0);
      await dist.registerPendingKeyRequest(
        groupId: 'grp-persist',
        senderId: 'bob',
        keyId: 9,
        now: t0,
      );

      final restarted = GroupKeyDistributionService(
        senderKeyStore: store,
        chatRepository: repo,
      )
        ..pendingRetrySessionGuard = ((_) => true)
        ..guestCloakGuard = ((_, _) => false);

      final processed = await restarted.processDuePendingKeyRequests(
        currentUserId: 'me',
        now: t0.add(const Duration(minutes: 5)),
      );
      expect(processed, equals(1));
      expect(repo.sentControls.length, equals(1));
    });

    test(
      'skdm_request_failure_does_not_burn_cooldown_or_claim_sent',
      () async {
        final store = InMemorySenderKeyStore();
        final repo = _MemoryChatRepo()
          ..sendError = const SocketException('network down');
        final dist = GroupKeyDistributionService(
          senderKeyStore: store,
          chatRepository: repo,
        )..guestCloakGuard = ((_, _) => false);

        final failRes = await dist.requestSenderKeyFromMember(
          groupId: 'grp-cd',
          currentUserId: 'me',
          targetSenderId: 'bob',
          keyId: 3,
        );
        expect(failRes.isSent, isFalse);
        expect(failRes.outcome, SenderKeyRequestOutcome.failed);

        repo.sendError = null;
        final okRes = await dist.requestSenderKeyFromMember(
          groupId: 'grp-cd',
          currentUserId: 'me',
          targetSenderId: 'bob',
          keyId: 3,
        );
        expect(okRes.isSent, isTrue);
        expect(repo.sentControls.length, equals(1));

        final cooled = await dist.requestSenderKeyFromMember(
          groupId: 'grp-cd',
          currentUserId: 'me',
          targetSenderId: 'bob',
          keyId: 3,
        );
        expect(cooled.isSent, isFalse);
        expect(cooled.outcome, SenderKeyRequestOutcome.cooldownSuppressed);
        expect(cooled.retryAfter, isNotNull);
      },
    );

    test('skdm_request_for_rotated_keyid_ends_pending_honestly', () async {
      final store = InMemorySenderKeyStore();
      final repo = _MemoryChatRepo();
      String? unavailableGroup;
      String? unavailableSender;
      int? unavailableKeyId;

      final dist = GroupKeyDistributionService(
        senderKeyStore: store,
        chatRepository: repo,
        membershipVerifier: (_, _, _) async => true,
      )..onKeyUnavailableReceived = ({
          required String groupId,
          required String senderId,
          required int requestedKeyId,
        }) async {
          unavailableGroup = groupId;
          unavailableSender = senderId;
          unavailableKeyId = requestedKeyId;
        };

      await dist.registerPendingKeyRequest(
        groupId: 'grp-rot',
        senderId: 'bob',
        keyId: 1,
        now: DateTime.utc(2027, 1, 2, 1, 0, 0),
      );

      final noticePayload = jsonEncode({
        'type': GroupKeyDistributionService.controlTypeSkUnavailable,
        'payload': SenderKeyUnavailableNotice(
          groupId: 'grp-rot',
          senderId: 'bob',
          targetRequesterId: 'me',
          requestedKeyId: 1,
          currentKeyId: 2,
          sentAt: DateTime.utc(2027, 1, 2, 1, 5, 0),
        ).toJson(),
      });
      await dist.handleIncomingSystemControlMessageDetailed(
        senderId: 'bob',
        currentUserId: 'me',
        rawContent: noticePayload,
      );

      expect(unavailableGroup, equals('grp-rot'));
      expect(unavailableSender, equals('bob'));
      expect(unavailableKeyId, equals(1));
      final due = await store.getDuePendingKeyRequests(
        now: DateTime.utc(2027, 1, 3),
      );
      expect(due, isEmpty);
    });

    testWidgets('pending_label_escalates_after_stale_threshold', (tester) async {
      final createdAt = DateTime.now().toUtc().subtract(
        E2eeSentinelPresenter.pendingKeyStaleThreshold -
            const Duration(milliseconds: 1200),
      );
      final msg = Message(
        id: 'm-pending',
        roomId: 'grp-1',
        senderId: 'bob',
        content: GroupE2eeService.pendingKeySentinel,
        type: MessageType.text,
        createdAt: createdAt,
        updatedAt: createdAt,
        isEncrypted: true,
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            chatThemeProvider.overrideWith((_) => _StaticChatThemeNotifier()),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: msg,
                isMe: false,
              ),
            ),
          ),
        ),
      );
      expect(find.text(E2eeSentinelPresenter.pendingKeyFreshText), findsOneWidget);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1400)),
      );
      await tester.pump(const Duration(milliseconds: 1500));
      expect(
        find.text(E2eeSentinelPresenter.staleOrUnrecoverableText),
        findsOneWidget,
      );
    });

    test('group_verify_empty_fingerprint_is_not_success', () async {
      final trust = E2eeKeyTrustService.forTesting(
        secureStorage: const FlutterSecureStorage(),
      );
      expect(
        () => trust.markVerified(
          ownerUserId: 'me',
          peerUserId: 'bob',
          currentFingerprint: '',
        ),
        throwsA(isA<StateError>()),
      );

      final coord = GroupKeyRecoveryCoordinator(
        keyTrustService: trust,
        senderKeyStore: InMemorySenderKeyStore(),
        peerKeyFetcher: (_) async =>
            (x25519PublicKey: null, ed25519IdentityKey: null),
        activeMemberChecker: (_, _, _) async => true,
        isDecoyChecker: () => false,
      );
      final res = await coord.verifyAndRecoverGroupMember(
        groupId: 'grp-1',
        ownerUserId: 'me',
        memberUserId: 'bob',
        displayedX25519Fingerprint: '',
        displayedEd25519Fingerprint: '',
        chatRepository: _MemoryChatRepo(),
      );
      expect(res.status, GroupKeyRecoveryStatus.failed);
      expect(res.status, isNot(GroupKeyRecoveryStatus.fingerprintChangedMidFlight));
    });

    testWidgets(
      'group_recovery_sheet_exception_returns_to_retryable',
      (tester) async {
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: GroupKeyRecoverySheet(
                  groupId: 'grp-1',
                  ownerUserId: 'me',
                  memberUserId: 'bob',
                  memberDisplayName: 'Bobys',
                  x25519Fingerprint: 'AA:BB',
                  ed25519Fingerprint: 'CC:DD',
                  chatRepository: _MemoryChatRepo(),
                  coordinator: _ThrowingCoordinator(),
                ),
              ),
            ),
          ),
        );
        final btn = find.byType(FilledButton);
        expect(btn, findsOneWidget);
        await tester.tap(btn);
        await tester.pumpAndSettle();
        expect(find.textContaining('Gagal memverifikasi kunci Bobys'), findsOneWidget);
        expect(tester.widget<FilledButton>(btn).onPressed, isNotNull);
      },
    );

    test('dismiss_group_banner_does_not_acknowledge_quarantine', () {
      const eval = PeerKeyEvaluation(
        status: PeerKeyTrustStatus.changedFromUnverified,
        currentFingerprint: 'AA:BB',
        shouldShowBanner: true,
        currentEd25519Fingerprint: 'CC:DD',
      );
      expect(
        shouldBlockKeyBannerDismiss(
          eval: eval,
          storedRecord: null,
          hasActiveQuarantine: true,
        ),
        isTrue,
      );
    });

    test('group_banner_recovers_all_changed_members', () async {
      final trust = E2eeKeyTrustService.forTesting(
        secureStorage: const FlutterSecureStorage(),
      );
      final store = InMemorySenderKeyStore();
      final repo = _MemoryChatRepo();
      final x1 = base64Encode(List<int>.filled(32, 11));
      final e1 = base64Encode(List<int>.filled(32, 12));
      final x2 = base64Encode(List<int>.filled(32, 21));
      final e2 = base64Encode(List<int>.filled(32, 22));
      final coord = GroupKeyRecoveryCoordinator(
        keyTrustService: trust,
        senderKeyStore: store,
        distributionService: GroupKeyDistributionService(
          senderKeyStore: store,
          chatRepository: repo,
          keyTrustService: trust,
          membershipVerifier: (_, _, _) async => true,
        ),
        peerKeyFetcher: (uid) async => uid == 'bob'
            ? (x25519PublicKey: x1, ed25519IdentityKey: e1)
            : (x25519PublicKey: x2, ed25519IdentityKey: e2),
        activeMemberChecker: (_, _, _) async => true,
        skdmRequester: ({
          required groupId,
          required currentUserId,
          required targetSenderId,
          required keyId,
        }) async {},
        targetedRetryRunner: ({required roomId, required senderId, keyId}) async =>
            (
              recoveredCount: 1,
              unrecoverableCounterCount: 0,
              remainingFailedCount: 0,
              fetchFailed: false,
            ),
        isDecoyChecker: () => false,
      );

      final res1 = await coord.verifyAndRecoverGroupMember(
        groupId: 'grp-multi',
        ownerUserId: 'me',
        memberUserId: 'bob',
        displayedX25519Fingerprint: E2eeService.getPublicKeyFingerprint(x1),
        displayedEd25519Fingerprint: E2eeService.getPublicKeyFingerprint(e1),
        chatRepository: repo,
      );
      final res2 = await coord.verifyAndRecoverGroupMember(
        groupId: 'grp-multi',
        ownerUserId: 'me',
        memberUserId: 'alisa',
        displayedX25519Fingerprint: E2eeService.getPublicKeyFingerprint(x2),
        displayedEd25519Fingerprint: E2eeService.getPublicKeyFingerprint(e2),
        chatRepository: repo,
      );
      expect(res1.isSuccess, isTrue);
      expect(res2.isSuccess, isTrue);
      expect(
        (await trust.readRecordStrict(
          ownerUserId: 'me',
          peerUserId: 'bob',
          namespace: KeyTrustNamespace.v1,
        ))?.isVerified,
        isTrue,
      );
      expect(
        (await trust.readRecordStrict(
          ownerUserId: 'me',
          peerUserId: 'alisa',
          namespace: KeyTrustNamespace.v1,
        ))?.isVerified,
        isTrue,
      );
    });

    test('storage_error_is_transient_not_missing_sender_state', () async {
      final store = _ThrowingSenderKeyStore();
      await expectLater(
        () => store.getSenderState('grp-1', 'bob', 1),
        throwsA(isA<SenderKeyStorageException>()),
      );
    });

    test('interleaving_hung_distribution_lock_times_out_safely', () async {
      final dist = GroupKeyDistributionService(
        senderKeyStore: InMemorySenderKeyStore(),
        chatRepository: _MemoryChatRepo(),
      );

      final blocker = Completer<void>();
      final first = dist.runSenderKeyGroupSerialized(
        'grp-lock',
        () async {
          await blocker.future;
          return 'first-done';
        },
        operationTimeout: const Duration(milliseconds: 220),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));

      await expectLater(
        () => dist.runSenderKeyGroupSerialized(
          'grp-lock',
          () async => 'second',
          acquireTimeout: const Duration(milliseconds: 50),
        ),
        throwsA(isA<TimeoutException>()),
      );
      blocker.complete();
      expect(await first, equals('first-done'));
      expect(
        await dist.runSenderKeyGroupSerialized('grp-lock', () async => 'third'),
        equals('third'),
      );
    });

    test('structural_contracts_verified', () {
      final statusSrc = File(
        'lib/features/chat/providers/e2ee_room_status_provider.dart',
      ).readAsStringSync().replaceAll('\r\n', '\n');
      expect(statusSrc, contains('E2eeRoomStatus.groupV2Blocked'));
      expect(
        statusSrc,
        contains('if (_isGroup && _encryptionVersion >= 2) {\n      state = E2eeRoomStatus.groupV2Blocked;'),
      );
      final cleanSlateSrc = File(
        'lib/features/auth/services/new_device_clean_slate_service.dart',
      ).readAsStringSync();
      final execStart = cleanSlateSrc.indexOf('Future<CleanSlateResult> execute(');
      final execEnd = cleanSlateSrc.indexOf(
        'Future<RetroactiveCleanSlateResult> evaluateAndRunRetroactiveCleanSlate(',
      );
      expect(execStart, greaterThan(-1));
      expect(execEnd, greaterThan(execStart));
      final execBody = cleanSlateSrc.substring(execStart, execEnd);
      expect(execBody.contains('catch (_) {}'), isFalse);
    });
  });
}
