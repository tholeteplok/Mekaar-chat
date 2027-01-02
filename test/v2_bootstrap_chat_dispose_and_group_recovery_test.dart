import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/aegis_memory_guard_service.dart';
import 'package:mekaar_chat/data/services/app_lifecycle_grace_coordinator.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/chat/providers/chat_draft_provider.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/services/group_key_recovery_coordinator.dart';
import 'package:mekaar_chat/features/chat/screens/chat_screen.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MinimalV2Bridge implements ProtocolV2NativeBridge {
  int initCalls = 0;

  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async {
    initCalls++;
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
      '00000';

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
      '{}';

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
      (
        x25519: List<int>.filled(32, 1),
        ed25519: List<int>.filled(32, 2),
      );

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

class _MinimalV2Transport implements ProtocolV2RemoteTransport {
  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async => {
        'olm_otk_count': 50,
        'bundle_serial': 1,
        'has_olm_fallback': true,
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
  Future<bool> upgradeRoomEncryptionV2(String roomId) async => false;
}

class _FailingSkRequestChatRepo extends ChatRepository {
  _FailingSkRequestChatRepo(this.errorToThrow) : super(SupabaseService());

  final Object? errorToThrow;
  int sendCount = 0;
  final List<String> sentPayloads = [];

  @override
  Future<String> createRoom(
    String otherUserId,
    String type, {
    bool screenshotProtectionEnabled = true,
  }) async =>
      'direct-$otherUserId';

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
    sendCount++;
    if (errorToThrow != null) throw errorToThrow!;
    sentPayloads.add(content);
    final now = DateTime.utc(2027, 1, 2, 0, 0, 0);
    return Message(
      id: 'skreq_$sendCount',
      roomId: roomId,
      senderId: 'me',
      content: content,
      type: type,
      createdAt: now,
      updatedAt: now,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      return Directory.systemTemp.path;
    });
  });

  tearDown(() {
    AegisMemoryGuardService.instance.forceReleaseModeForTest = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
  });

  test(
    'ProtocolV2Service.retryBootstrap jatuh ke currentUserId fallback saat belum pernah bootstrap',
    () async {
      final bridge = _MinimalV2Bridge();
      final v2 = ProtocolV2Service(
        bridge: bridge,
        transport: _MinimalV2Transport(),
      );
      await NewDeviceCleanSlateService.instance.writeDecision(
        userId: 'uid-fallback-01',
        decision: CleanSlateDecision.notNeeded,
      );
      v2.protocolV2EnabledOverride = true;
      v2.currentUserIdResolverForTest = () => 'uid-fallback-01';

      final ok = await v2.retryBootstrap();
      expect(ok, isTrue);
      expect(bridge.initCalls, 1);
      expect(v2.isEngineReady, isTrue);
      await v2.closeSession();
    },
  );

  test(
    'ProtocolV2Service.classifyBootstrapFailureCode mengembalikan label aman tanpa bocoran secret/path',
    () {
      expect(
        ProtocolV2Service.classifyBootstrapFailureCode(
          'KEYSTORE_MASTER_KEY_MISSING: /data/user/0/secret',
        ),
        'Kunci perangkat (Keystore) hilang',
      );
      expect(
        ProtocolV2Service.classifyBootstrapFailureCode(
          'DynamicLibrary failed loading libmekaar_aegis_core.so',
        ),
        'Komponen kripto native (FFI)',
      );
      expect(
        ProtocolV2Service.classifyBootstrapFailureCode(
          'Gagal membuka DB kripto redb: Database already open. Cannot acquire lock.',
        ),
        'Penyimpanan lokal terkunci (redb)',
      );
      expect(
        ProtocolV2Service.classifyBootstrapFailureCode(
          'Verifikasi AEAD entry redb gagal',
        ),
        'Penyimpanan lokal (redb)',
      );
      expect(
        ProtocolV2Service.classifyBootstrapFailureCode(
          'PostgrestException(code: 42501, Rollback bundle ditolak)',
        ),
        'Sinkronisasi server (RPC)',
      );
      expect(
        ProtocolV2Service.classifyBootstrapFailureCode(''),
        'Koneksi / inisialisasi',
      );
    },
  );

  test(
    'AegisMemoryGuardService.storeKey fail-closed di release mode',
    () async {
      AegisMemoryGuardService.instance.forceReleaseModeForTest = true;
      // Jalur init Protokol v2 wajib fail-closed di release mode.
      await expectLater(
        () => AegisMemoryGuardService.instance.storeKey(
          List<int>.filled(32, 9),
          failClosedInRelease: true,
        ),
        throwsA(anything),
      );
      // Jalur default (fallback Pure-Dart SOS) tetap berjalan tanpa melempar.
      final slot = await AegisMemoryGuardService.instance.storeKey(
        List<int>.filled(32, 9),
      );
      expect(slot, isA<BigInt>());
    },
  );

  test(
    'GroupKeyRecoveryCoordinator mengembalikan failed jujur saat group_sk_request terblokir v2 atau error jaringan dan melewati cooldown manual',
    () async {
      final ed = Ed25519();
      final edKp = await ed.newKeyPair();
      final edPubB64 = base64Encode((await edKp.extractPublicKey()).bytes);
      final xPubB64 = base64Encode(List<int>.filled(32, 7));
      final xFp = E2eeService.getPublicKeyFingerprint(xPubB64);
      final edFp = E2eeService.getPublicKeyFingerprint(edPubB64);

      final store = InMemorySenderKeyStore();
      final groupE2ee = GroupE2eeService(store: store);
      final trust = E2eeKeyTrustService.forTesting();

      // 1. V2 downgrade blocked -> failed jujur
      final blockedRepo = _FailingSkRequestChatRepo(
        const ProtocolV2DowngradeBlockedException(
          roomId: 'direct-bobys',
          peerUserId: 'bobys',
          message: 'Room sudah Protokol v2',
        ),
      );
      final blockedDist = GroupKeyDistributionService(
        groupE2eeService: groupE2ee,
        chatRepository: blockedRepo,
        senderKeyStore: store,
        keyTrustService: trust,
      );
      final blockedCoord = GroupKeyRecoveryCoordinator(
        keyTrustService: trust,
        groupE2eeService: groupE2ee,
        senderKeyStore: store,
        distributionService: blockedDist,
        peerKeyFetcher: (_) async =>
            (x25519PublicKey: xPubB64, ed25519IdentityKey: edPubB64),
        activeMemberChecker: (_, _, _) async => true,
        targetedRetryRunner: ({
          required roomId,
          required senderId,
          int? keyId,
        }) async =>
            (
              recoveredCount: 0,
              unrecoverableCounterCount: 0,
              remainingFailedCount: 0,
              fetchFailed: false,
            ),
        isDecoyChecker: () => false,
      );

      final resBlocked = await blockedCoord.verifyAndRecoverGroupMember(
        groupId: 'grp-1',
        ownerUserId: 'me',
        memberUserId: 'bobys',
        displayedX25519Fingerprint: xFp,
        displayedEd25519Fingerprint: edFp,
        chatRepository: blockedRepo,
        preferredKeyId: 42,
      );
      expect(resBlocked.status, GroupKeyRecoveryStatus.failed);
      expect(resBlocked.errorMessage, contains('Enkripsi v2 belum siap'));
      expect(blockedRepo.sendCount, 1);

      // 2. Manual bypass cooldown + preferredKeyId forwarded
      final okRepo = _FailingSkRequestChatRepo(null);
      final okDist = GroupKeyDistributionService(
        groupE2eeService: groupE2ee,
        chatRepository: okRepo,
        senderKeyStore: store,
        keyTrustService: trust,
      );
      // Isi cooldown terlebih dulu via panggilan otomatis biasa.
      final firstSent = await okDist.requestSenderKeyFromMember(
        groupId: 'grp-1',
        currentUserId: 'me',
        targetSenderId: 'bobys',
        keyId: 77,
      );
      expect(firstSent.isSent, isTrue);
      final skippedByCooldown = await okDist.requestSenderKeyFromMember(
        groupId: 'grp-1',
        currentUserId: 'me',
        targetSenderId: 'bobys',
        keyId: 77,
      );
      expect(skippedByCooldown.isSent, isFalse);
      expect(
        skippedByCooldown.outcome,
        SenderKeyRequestOutcome.cooldownSuppressed,
      );

      final okCoord = GroupKeyRecoveryCoordinator(
        keyTrustService: trust,
        groupE2eeService: groupE2ee,
        senderKeyStore: store,
        distributionService: okDist,
        peerKeyFetcher: (_) async =>
            (x25519PublicKey: xPubB64, ed25519IdentityKey: edPubB64),
        activeMemberChecker: (_, _, _) async => true,
        targetedRetryRunner: ({
          required roomId,
          required senderId,
          int? keyId,
        }) async =>
            (
              recoveredCount: 0,
              unrecoverableCounterCount: 0,
              remainingFailedCount: 0,
              fetchFailed: false,
            ),
        isDecoyChecker: () => false,
      );
      final resOk = await okCoord.verifyAndRecoverGroupMember(
        groupId: 'grp-1',
        ownerUserId: 'me',
        memberUserId: 'bobys',
        displayedX25519Fingerprint: xFp,
        displayedEd25519Fingerprint: edFp,
        chatRepository: okRepo,
        preferredKeyId: 77,
      );
      expect(resOk.status, GroupKeyRecoveryStatus.verifiedAwaitingSkdm);
      expect(okRepo.sendCount, 2);
      final decoded = jsonDecode(okRepo.sentPayloads.last) as Map<String, dynamic>;
      final payload = decoded['payload'] as Map<String, dynamic>;
      expect(payload['kid'], 77);
    },
  );

  test(
    'shouldBlockKeyBannerDismiss memblokir penutupan banner grup untuk changedFromVerified',
    () {
      const eval = PeerKeyEvaluation(
        status: PeerKeyTrustStatus.changedFromVerified,
        currentFingerprint: 'fp-new',
        previousFingerprint: 'fp-old',
        shouldShowBanner: true,
      );
      expect(
        shouldBlockKeyBannerDismiss(eval: eval, storedRecord: null),
        isTrue,
      );
    },
  );

  testWidgets(
    'ChatBubble sentinel pada bubble pengirim (isMe=true) memakai warna kontras tinggi',
    (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'mekaar_chat_theme_pref': jsonEncode(
          const ChatThemePreference(customFontFamily: 'sans-serif').toJson(),
        ),
      });

      final unrecoverableMsg = Message(
        id: 'm1',
        roomId: 'r1',
        senderId: 'me',
        content: GroupE2eeService.unrecoverableCounterSentinel,
        type: MessageType.text,
        createdAt: DateTime.utc(2027, 1, 2, 1, 0, 0),
        updatedAt: DateTime.utc(2027, 1, 2, 1, 0, 0),
      );
      final undecryptableMsg = Message(
        id: 'm2',
        roomId: 'r1',
        senderId: 'me',
        content: E2eeService.undecryptableSentinel,
        type: MessageType.text,
        createdAt: DateTime.utc(2027, 1, 2, 1, 1, 0),
        updatedAt: DateTime.utc(2027, 1, 2, 1, 1, 0),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            chatThemeProvider.overrideWith((ref) => _SansSerifChatThemeNotifier()),
          ],
          child: MaterialApp(
            theme: ThemeData(fontFamily: 'sans-serif'),
            home: Scaffold(
              body: Column(
                children: [
                  ChatBubble(
                    message: unrecoverableMsg,
                    isMe: true,
                    senderName: 'Saya',
                  ),
                  ChatBubble(
                    message: undecryptableMsg,
                    isMe: true,
                    senderName: 'Saya',
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final unrecoverableText = tester.widget<Text>(
        find.text('Pesan tidak dapat dipulihkan'),
      );
      expect(unrecoverableText.style?.color, isNotNull);
      expect(
        unrecoverableText.style!.color!.computeLuminance(),
        greaterThan(0.5),
      );

      final undecryptableText = tester.widget<Text>(
        find.text('Pesan tidak dapat dibaca'),
      );
      expect(undecryptableText.style?.color, isNotNull);
      expect(
        undecryptableText.style!.color!.computeLuminance(),
        greaterThan(0.5),
      );
    },
  );

  testWidgets(
    'Mutasi ChatDraftsNotifier dan activeRoomIdProvider yang ditunda dari dispose() tidak melempar Riverpod build-time error',
    (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      // Verifikasi pola dispose() yang sekarang dipakai ChatScreen tidak melempar
      // StateError/AssertionError saat widget dilepas dengan draf aktif.
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: _DisposeDraftProbe(container: container),
          ),
        ),
      );
      await tester.pump();

      // Unmount widget
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: SizedBox.shrink()),
        ),
      );
      await tester.pump(const Duration(milliseconds: 20));
      expect(tester.takeException(), isNull);
      expect(container.read(chatDraftsProvider)['room-1']?.content, 'Tes');
      expect(container.read(activeRoomIdProvider), isNull);
    },
  );

  test(
    'AppLifecycleGraceCoordinator.runSerializedTeardown membatalkan zeroizeAllKeys dan lockVault saat onAppResumed terjadi di tengah closeV2Session',
    () async {
      final coord = AppLifecycleGraceCoordinator.instance;
      coord.resetForTesting();
      final closeGate = Completer<void>();
      var closeCalled = false;
      var zeroizeCalled = false;
      var lockCalled = false;

      final teardown = coord.runSerializedTeardown(
        closeV2Session: () async {
          closeCalled = true;
          await closeGate.future;
        },
        zeroizeAllKeys: () async {
          zeroizeCalled = true;
        },
        lockVault: () async {
          lockCalled = true;
        },
      );

      // Pastikan closeV2Session sudah mulai berjalan lalu pengguna langsung resume.
      await Future<void>.microtask(() {});
      expect(closeCalled, isTrue);
      coord.onAppResumed();
      closeGate.complete();
      await teardown;

      expect(zeroizeCalled, isFalse);
      expect(lockCalled, isFalse);
      coord.resetForTesting();
    },
  );
}

class _DisposeDraftProbe extends StatefulWidget {
  const _DisposeDraftProbe({required this.container});
  final ProviderContainer container;

  @override
  State<_DisposeDraftProbe> createState() => _DisposeDraftProbeState();
}

class _DisposeDraftProbeState extends State<_DisposeDraftProbe> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.container.read(activeRoomIdProvider.notifier).state = 'room-1';
    });
  }

  @override
  void dispose() {
    final container = widget.container;
    unawaited(
      Future<void>.microtask(() {
        container.read(chatDraftsProvider.notifier).setDraft(
              roomId: 'room-1',
              content: 'Tes',
              isBurnOnExit: false,
              flushNow: true,
            );
        if (container.read(activeRoomIdProvider) == 'room-1') {
          container.read(activeRoomIdProvider.notifier).state = null;
        }
      }),
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

class _SansSerifChatThemeNotifier extends ChatThemeNotifier {
  _SansSerifChatThemeNotifier() {
    state = const AsyncValue.data(
      ChatThemePreference(customFontFamily: 'sans-serif'),
    );
  }
}
