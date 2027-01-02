import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/dimensions.dart';
import 'package:mekaar_chat/core/widgets/bubbles/bubble_media_helper.dart';
import 'package:mekaar_chat/core/widgets/bubbles/image_bubble.dart';
import 'package:mekaar_chat/core/widgets/bubbles/media_album_bubble.dart';
import 'package:mekaar_chat/core/widgets/bubbles/media_outline_frame.dart';
import 'package:mekaar_chat/core/widgets/bubbles/video_bubble.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_decryption_coordinator.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemStorage extends FlutterSecureStorage {
  final Map<String, String> data = {};

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async =>
      data[key];

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      data.remove(key);
    } else {
      data[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    data.remove(key);
  }
}

class _SimControlV2Bridge implements ProtocolV2NativeBridge {
  Object? decryptError;

  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async =>
      BigInt.one;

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
        'user_id': 'u-alice',
        'device_id': deviceId,
        'device_epoch': deviceEpoch,
        'serial': 1,
        'identity': {
          'x25519': List<int>.filled(32, 1),
          'ed25519': List<int>.filled(32, 2),
        },
        'one_time_prekeys': const <Map<String, dynamic>>[],
      });

  @override
  Future<({List<int> x25519, List<int> ed25519})> getLocalIdentity(
    BigInt handleId,
  ) async =>
      (
        x25519: List<int>.filled(32, 1),
        ed25519: List<int>.filled(32, 2),
      );

  @override
  Future<List<int>> decryptEnvelopeJson({
    required BigInt handleId,
    required String messageId,
    required String peerUserId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
    required String envelopeJson,
  }) async {
    throw decryptError ??
        StateError('Pesan pertama sesi v2 wajib berupa PreKey pada PQ epoch 1');
  }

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
  Future<bool> resetPeerSession({
    required BigInt handleId,
    required String peerUserId,
  }) async =>
      true;

  @override
  Future<bool> needsFallbackRotation({required BigInt handleId}) async => false;

  @override
  Future<void> markPrekeysPublished({required BigInt handleId}) async {}

  @override
  Future<String> refillPrekeysJson({
    required BigInt handleId,
    required String deviceId,
    required int targetCount,
  }) async =>
      '[]';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FixedChatThemeNotifier extends ChatThemeNotifier {
  _FixedChatThemeNotifier(ChatThemePreference pref) {
    state = AsyncValue.data(pref);
  }
}

class _SimControlV2Transport implements ProtocolV2RemoteTransport {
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
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String peerUserId,
  ) async =>
      (
        x25519: List<int>.filled(32, 4),
        ed25519: List<int>.filled(32, 5),
      );

  @override
  Future<int> fetchActiveDeviceEpoch(String deviceId) async => 1;

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async => const {};

  Map<String, dynamic> _peerRow(String targetProfileId) => {
        'user_id': targetProfileId,
        'device_id': 'dev-peer',
        'device_epoch': 1,
        'bundle_serial': 1,
        'identity_x25519': base64Encode(List<int>.filled(32, 4)),
        'identity_ed25519': base64Encode(List<int>.filled(32, 5)),
        'pq_pk': base64Encode(List<int>.filled(32, 6)),
        'bundle_signature': base64Encode(List<int>.filled(64, 7)),
      };

  @override
  Future<Map<String, dynamic>?> fetchPeerSignedIdentityBundle(
    String targetProfileId,
  ) async =>
      _peerRow(targetProfileId);

  @override
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  ) async =>
      PeerBundleLookupResult(
        status: PeerBundleLookupStatus.found,
        row: _peerRow(targetProfileId),
      );

  @override
  Future<bool> hasPeerBundle(String targetProfileId) async => true;

  @override
  Future<bool> upgradeRoomEncryptionV2(String roomId) async => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Message _msg({
  required String id,
  required String roomId,
  required String senderId,
  required String content,
  MessageType type = MessageType.text,
  String? mediaUrl,
  bool isEncrypted = true,
  int encryptionVersion = 2,
  bool isControlEvent = false,
  bool isPermanentDecryptFailure = false,
  bool isViewOnce = false,
}) {
  final ts = DateTime.utc(2027, 1, 2, 10, 0);
  return Message(
    id: id,
    roomId: roomId,
    senderId: senderId,
    content: content,
    mediaUrl: mediaUrl,
    type: type,
    isEncrypted: isEncrypted,
    encryptionVersion: encryptionVersion,
    isControlEvent: isControlEvent,
    isPermanentDecryptFailure: isPermanentDecryptFailure,
    isViewOnce: isViewOnce,
    createdAt: ts,
    updatedAt: ts,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 1x1 transparent PNG bytes valid untuk Image.file
  final png1x1 = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
  );

  late Directory tempDir;
  late File tempImage;

  setUpAll(() {
    SharedPreferences.setMockInitialValues({});
    tempDir = Directory.systemTemp.createTempSync('mekaar_media_outline_');
    tempImage = File('${tempDir.path}/sample.png')..writeAsBytesSync(png1x1);
  });

  tearDownAll(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('Token & MekaarMediaOutlineFrame', () {
    testWidgets('mediaOutlineOf adaptif light/dark & mediaOutlineWidth = 1.0',
        (tester) async {
      expect(MekaarSizes.mediaOutlineWidth, 1.0);
      Color? lightColor;
      Color? darkColor;

      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('light-app'),
          theme: ThemeData.light(),
          home: Builder(
            builder: (ctx) {
              lightColor = MekaarColors.mediaOutlineOf(ctx);
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('dark-app'),
          theme: ThemeData.dark(),
          home: Builder(
            builder: (ctx) {
              darkColor = MekaarColors.mediaOutlineOf(ctx);
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      expect(lightColor, MekaarColors.mediaOutlineLight);
      expect(darkColor, MekaarColors.mediaOutlineDark);
    });

    testWidgets('MekaarMediaOutlineFrame memakai foreground border 1px saat aktif',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(),
          home: Scaffold(
            body: MekaarMediaOutlineFrame(
              borderRadius: BorderRadius.circular(16),
              child: const SizedBox(width: 100, height: 100),
            ),
          ),
        ),
      );

      final decorated = tester.widget<DecoratedBox>(find.byType(DecoratedBox));
      expect(decorated.position, DecorationPosition.foreground);
      final box = decorated.decoration as BoxDecoration;
      expect(box.border, isA<Border>());
      final border = box.border! as Border;
      expect(border.top.width, MekaarSizes.mediaOutlineWidth);
      expect(border.top.color, MekaarColors.mediaOutlineLight);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(),
          home: Scaffold(
            body: MekaarMediaOutlineFrame(
              borderRadius: BorderRadius.circular(16),
              enabled: false,
              child: const SizedBox(width: 100, height: 100),
            ),
          ),
        ),
      );
      expect(find.byType(DecoratedBox), findsNothing);
      expect(find.byType(ClipRRect), findsOneWidget);
    });
  });

  group('Outline media pada ImageBubble, VideoBubble & MediaAlbumBubble', () {
    testWidgets('ImageBubble frameless & caption non-comic memakai outline; sticker & comic tidak',
        (tester) async {
      const imgUrl = 'https://media.test/outline-img.png';
      final imgMsg = _msg(
        id: 'img-outline-1',
        roomId: 'r-outline',
        senderId: 'bob',
        content: 'foto',
        type: MessageType.image,
        mediaUrl: imgUrl,
        isEncrypted: false,
      );
      registerLocalMedia(imgMsg.id, tempImage, url: imgUrl);

      // 1. Frameless non-comic
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ImageBubble(
                message: imgMsg,
                textColor: Colors.black,
                isPureFrameless: true,
                onViewOnceOpened: () {},
              ),
            ),
          ),
        ),
      );
      expect(find.byType(MekaarMediaOutlineFrame), findsOneWidget);

      // 2. Ber-caption non-comic
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ImageBubble(
                message: imgMsg,
                textColor: Colors.black,
                isPureFrameless: false,
                caption: 'Tangkapan layar',
                onViewOnceOpened: () {},
              ),
            ),
          ),
        ),
      );
      expect(find.byType(MekaarMediaOutlineFrame), findsOneWidget);

      // 3. Sticker tidak memakai MekaarMediaOutlineFrame
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ImageBubble(
                message: imgMsg,
                textColor: Colors.black,
                isSticker: true,
                onViewOnceOpened: () {},
              ),
            ),
          ),
        ),
      );
      expect(find.byType(MekaarMediaOutlineFrame), findsNothing);

      // 4. Comic tetap memakai border komik, bukan MekaarMediaOutlineFrame
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: ImageBubble(
                message: imgMsg,
                textColor: Colors.black,
                isComic: true,
                isPureFrameless: true,
                onViewOnceOpened: () {},
              ),
            ),
          ),
        ),
      );
      expect(find.byType(MekaarMediaOutlineFrame), findsNothing);
    });

    testWidgets('VideoBubble non-comic memakai MekaarMediaOutlineFrame; comic tidak',
        (tester) async {
      final vidMsg = _msg(
        id: 'vid-outline-1',
        roomId: 'r-outline',
        senderId: 'bob',
        content: 'video',
        type: MessageType.video,
        isEncrypted: false,
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: VideoBubble(
                message: vidMsg,
                textColor: Colors.black,
                isComic: false,
              ),
            ),
          ),
        ),
      );
      expect(find.byType(MekaarMediaOutlineFrame), findsOneWidget);

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: VideoBubble(
                message: vidMsg,
                textColor: Colors.black,
                isComic: true,
              ),
            ),
          ),
        ),
      );
      expect(find.byType(MekaarMediaOutlineFrame), findsNothing);
    });

    testWidgets('MediaAlbumBubble non-comic memakai MekaarMediaOutlineFrame; comic tidak',
        (tester) async {
      const url1 = 'https://media.test/alb-1.png';
      const url2 = 'https://media.test/alb-2.png';
      final m1 = _msg(
        id: 'alb-outline-1',
        roomId: 'r-outline',
        senderId: 'bob',
        content: 'a1',
        type: MessageType.image,
        mediaUrl: url1,
        isEncrypted: false,
      );
      final m2 = _msg(
        id: 'alb-outline-2',
        roomId: 'r-outline',
        senderId: 'bob',
        content: 'a2',
        type: MessageType.image,
        mediaUrl: url2,
        isEncrypted: false,
      );
      registerLocalMedia(m1.id, tempImage, url: url1);
      registerLocalMedia(m2.id, tempImage, url: url2);

      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('album-mekaar'),
          overrides: [
            chatThemeProvider.overrideWith(
              (ref) => _FixedChatThemeNotifier(
                const ChatThemePreference(preset: ChatThemePreset.mekaar),
              ),
            ),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: MediaAlbumBubble(
                messages: [m1, m2],
                isMe: false,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(MekaarMediaOutlineFrame), findsOneWidget);

      SharedPreferences.setMockInitialValues({
        'mekaar_chat_theme_pref': jsonEncode(ChatThemePreference.comic.toJson()),
      });
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('album-comic'),
          overrides: [
            chatThemeProvider.overrideWith(
              (ref) => _FixedChatThemeNotifier(ChatThemePreference.comic),
            ),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: MediaAlbumBubble(
                messages: [m1, m2],
                isMe: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(MekaarMediaOutlineFrame), findsNothing);
    });
  });

  group('Kebijakan Bubble Kontrol DM', () {
    testWidgets('ChatBubble menekan isControlEvent=true dan tetap merender pesan biasa permanen',
        (tester) async {
      final ctrlMsg = _msg(
        id: 'ctrl-hidden-1',
        roomId: 'dm-1',
        senderId: 'bob',
        content: E2eeService.undecryptableSentinel,
        type: MessageType.system,
        isControlEvent: true,
        isPermanentDecryptFailure: true,
      );
      final userMsg = _msg(
        id: 'usr-perm-1',
        roomId: 'dm-1',
        senderId: 'bob',
        content: E2eeService.undecryptableSentinel,
        type: MessageType.text,
        isControlEvent: false,
        isPermanentDecryptFailure: true,
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  ChatBubble(
                    message: ctrlMsg,
                    isMe: false,
                    onRequestResend: (_) {},
                  ),
                  ChatBubble(
                    message: userMsg,
                    isMe: false,
                    onRequestResend: (_) {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      expect(find.text('Pesan tidak dapat dibaca'), findsOneWidget);
      expect(find.text('Minta kirim ulang'), findsOneWidget);
    });

    test('decryptAndHandleDirectMessage menekan kontrol v2 permanen (hide=1) dan transient (hide=0)',
        () async {
      final bridge = _SimControlV2Bridge();
      final transport = _SimControlV2Transport();
      final trust = E2eeKeyTrustService.forTesting(secureStorage: _MemStorage());
      final v2 = ProtocolV2Service(
        bridge: bridge,
        transport: transport,
        secureStorage: _MemStorage(),
        keyTrustService: trust,
      )..protocolV2EnabledOverride = true;
      await v2
          .ensureInitialized(userId: 'u-alice', dbPath: '/tmp/v2_ctrl_pol.redb')
          .timeout(const Duration(seconds: 5));

      final repo = ChatRepository(SupabaseService())
        ..protocolV2ServiceOverrideForTest = v2
        ..protocolV2CoordinatorOverrideForTest =
            ProtocolV2DecryptionCoordinator(service: v2)
        ..saveLocalMessageOverrideForTest = (_) async {}
        ..loadLocalMessageOverrideForTest = (_) async => null;

      var hideCalls = 0;
      repo.hideMessageOverrideForTest = (_, {String? roomId}) async {
        hideCalls++;
      };

      final env = jsonEncode({
        'header': {
          'v': 2,
          'sender_id': 'peer-bob',
          'room_id': 'room-c',
          'pq_epoch': 2,
          'olm_is_prekey': false,
        },
        'nonce': List<int>.filled(24, 1),
        'ciphertext': List<int>.filled(32, 2),
      });
      final ctrlMsg = _msg(
        id: 'ctrl-pol-1',
        roomId: 'room-c',
        senderId: 'peer-bob',
        content: env,
        type: MessageType.system,
        encryptionVersion: 2,
        isControlEvent: true,
      );

      // 1. Permanen (v2NormalOrOldEpoch) -> isControl=true, hideCalls=1
      bridge.decryptError =
          StateError('Pesan pertama sesi v2 wajib berupa PreKey pada PQ epoch 1');
      final permRes = await repo.decryptAndHandleDirectMessage(
        roomId: 'room-c',
        msg: ctrlMsg,
        currentUserId: 'u-alice',
      );
      expect(permRes.isUndecryptable, isTrue);
      expect(permRes.isPermanentDecryptFailure, isTrue);
      expect(permRes.isControl, isTrue);
      expect(hideCalls, 1);

      // 2. Transient (PEER_IDENTITY_CHANGED) -> isControl=true, hideCalls tetap 1
      bridge.decryptError = StateError('PEER_IDENTITY_CHANGED');
      final transRes = await repo.decryptAndHandleDirectMessage(
        roomId: 'room-c',
        msg: ctrlMsg.copyWith(id: 'ctrl-pol-2'),
        currentUserId: 'u-alice',
      );
      expect(transRes.isUndecryptable, isTrue);
      expect(transRes.isPermanentDecryptFailure, isFalse);
      expect(transRes.isControl, isTrue);
      expect(hideCalls, 1);
    });
  });
}
