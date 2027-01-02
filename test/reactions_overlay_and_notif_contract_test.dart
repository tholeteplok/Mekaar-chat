import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/colors.dart';
import 'package:mekaar_chat/core/constants/dimensions.dart';
import 'package:mekaar_chat/core/navigation/app_navigator.dart';
import 'package:mekaar_chat/core/widgets/avatar.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/core/widgets/mekaar_in_app_notification_banner.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/models/notification_preferences.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/notification_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_control_events.dart';
import 'package:mekaar_chat/data/services/push_notification_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/chat/providers/call_state_provider.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/message_notification_listener.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';
import 'package:mekaar_chat/features/settings/providers/notification_preferences_provider.dart';
import 'package:mekaar_chat/features/settings/providers/privacy_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show PostgresChangeEvent, PostgresChangePayload, User;

class _FixedChatThemeNotifier extends ChatThemeNotifier {
  _FixedChatThemeNotifier(ChatThemePreference pref) {
    state = AsyncValue.data(pref);
  }
}

class _FakeSupabaseService extends Fake implements SupabaseService {
  String? uid;
  @override
  String? get currentUserId => uid;
}

class _FakeChatRoomsNotifier extends StateNotifier<AsyncValue<List<Map<String, dynamic>>>>
    implements ChatRoomsNotifier {
  _FakeChatRoomsNotifier(List<Map<String, dynamic>> rooms)
      : super(AsyncValue.data(rooms));

  void setRooms(List<Map<String, dynamic>> rooms) {
    state = AsyncValue.data(rooms);
  }

  @override
  Future<void> refreshRooms({bool forceLoading = false}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeAuthNotifier extends StateNotifier<AuthState> implements AuthNotifier {
  _FakeAuthNotifier(super.initial);

  void setAuthState(AuthState next) {
    state = next;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeAutoLockController extends AutoLockController {
  final bool _locked;
  _FakeAutoLockController({required bool isLocked}) : _locked = isLocked;

  @override
  bool get isLockScreenActive => _locked;
}

class _FakeHiddenRoomIdsNotifier extends StateNotifier<Set<String>>
    implements HiddenRoomIdsNotifier {
  _FakeHiddenRoomIdsNotifier(super.initial);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeNotifPrefsNotifier
    extends StateNotifier<AsyncValue<NotificationPreferences>>
    implements NotificationPreferencesNotifier {
  _FakeNotifPrefsNotifier(NotificationPreferences prefs)
      : super(AsyncValue.data(prefs));

  void setPrefs(NotificationPreferences prefs) {
    state = AsyncValue.data(prefs);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeStealthNotifier extends StateNotifier<bool>
    implements StealthChatPreviewNotifier {
  _FakeStealthNotifier(super.initial);

  void setStealth(bool value) {
    state = value;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeActiveCallOverlayController extends ActiveCallOverlayController {
  void setActive(bool active) {
    state = active
        ? const ActiveCallOverlayState(
            session: ActiveCallSession(
              callId: 'call-1',
              roomId: 'room-call',
              chatName: 'Peer',
              callerId: 'u-me',
              receiverId: 'peer',
              isCaller: true,
              callType: 'voice',
              sessionKey: 'sess-1',
            ),
          )
        : const ActiveCallOverlayState();
  }
}

class _StubAuthRepo extends Fake implements AuthRepository {}

Message _msg({
  required String id,
  String roomId = 'r-1',
  String senderId = 'peer-1',
  String content = 'Halo dunia',
  MessageType type = MessageType.text,
  String? mediaUrl,
  bool isEncrypted = false,
  bool isDeleted = false,
  bool isEdited = false,
  DateTime? editedAt,
  DateTime? autoDeleteAt,
  Map<String, List<String>> reactions = const {},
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
    isDeleted: isDeleted,
    editedAt: isEdited ? (editedAt ?? ts.add(const Duration(minutes: 1))) : null,
    autoDeleteAt: autoDeleteAt,
    reactions: reactions,
    createdAt: ts,
    updatedAt: ts,
  );
}

User _fakeUser(String id) => User(
      id: id,
      appMetadata: const {},
      userMetadata: const {},
      aud: 'authenticated',
      createdAt: '2027-01-01T00:00:00Z',
    );

PostgresChangePayload _updatePayload({
  required Map<String, dynamic> oldRecord,
  required Map<String, dynamic> newRecord,
}) =>
    PostgresChangePayload(
      schema: 'public',
      table: 'messages',
      commitTimestamp: DateTime.utc(2027, 1, 2, 10, 0),
      eventType: PostgresChangeEvent.update,
      newRecord: newRecord,
      oldRecord: oldRecord,
      errors: null,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final png1x1 = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
  );
  late Directory tempDir;
  late File tempImage;

  setUpAll(() {
    tempDir = Directory.systemTemp.createTempSync('mekaar_reactions_contract_');
    tempImage = File('${tempDir.path}/sticker.png')..writeAsBytesSync(png1x1);
  });

  tearDownAll(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    NotificationService.debugNotificationSink = null;
    NotificationService.setOnNotificationTapForTest(null);
    MekaarInAppNotificationBanner.dismiss();
    await PushNotificationService.syncAppLocked(false);
  });

  tearDown(() async {
    NotificationService.debugNotificationSink = null;
    NotificationService.setOnNotificationTapForTest(null);
    MekaarInAppNotificationBanner.dismiss();
    await PushNotificationService.syncAppLocked(true);
  });

  ({
    ProviderContainer container,
    MessageNotificationListener listener,
    _FakeSupabaseService supa,
    _FakeAuthNotifier auth,
    _FakeAutoLockController autoLock,
    _FakeNotifPrefsNotifier prefs,
    _FakeStealthNotifier stealth,
    _FakeActiveCallOverlayController callOverlay,
    ChatRepository repo,
  }) buildNotifHarness({
    String currentUserId = 'u-me',
    List<Map<String, dynamic>> rooms = const [],
    bool isGuest = false,
    bool isLocked = false,
    bool lockedEnabled = false,
    bool groupNotifEnabled = true,
    bool stealthEnabled = false,
    Set<String> hiddenRoomIds = const {},
    Duration coalesceWindow = Duration.zero,
  }) {
    final supa = _FakeSupabaseService()..uid = currentUserId;
    final repo = ChatRepository(supa)
      ..resolveHistoryClearedMetaOverrideForTest = ((_) async => (
        isKnown: true,
        historyClearedAt: null,
      ));
    final auth = _FakeAuthNotifier(
      AuthState(
        user: _fakeUser(currentUserId),
        unlockMode: isGuest ? AuthUnlockMode.decoy : AuthUnlockMode.master,
      ),
    );
    final autoLock = _FakeAutoLockController(isLocked: isLocked);
    final prefs = _FakeNotifPrefsNotifier(
      NotificationPreferences(
        lockedNotificationsEnabled: lockedEnabled,
        groupNotificationsEnabled: groupNotifEnabled,
      ),
    );
    final stealth = _FakeStealthNotifier(stealthEnabled);
    final callOverlay = _FakeActiveCallOverlayController();
    final container = ProviderContainer(
      overrides: [
        supabaseServiceProvider.overrideWithValue(supa),
        chatRepositoryProvider.overrideWithValue(repo),
        chatRoomsProvider.overrideWith((_) => _FakeChatRoomsNotifier(rooms)),
        authRepositoryProvider.overrideWithValue(_StubAuthRepo()),
        authProvider.overrideWith((_) => auth),
        autoLockControllerProvider.overrideWith((_) => autoLock),
        notificationPreferencesProvider.overrideWith((_) => prefs),
        stealthChatPreviewProvider.overrideWith((_) => stealth),
        activeCallOverlayProvider.overrideWith((_) => callOverlay),
        hiddenRoomIdsProvider.overrideWith(
          (_) => _FakeHiddenRoomIdsNotifier(hiddenRoomIds),
        ),
        cloakedRoomIdsProvider.overrideWith((_) => hiddenRoomIds),
      ],
    );
    final listener = container.read(messageNotificationListenerProvider)
      ..reactionCoalesceWindow = coalesceWindow
      ..isRoomCloakedOverrideForTest = (({
        required String roomId,
        required String otherUserId,
      }) =>
          isGuest && hiddenRoomIds.contains(roomId))
      ..isRoomMutedOverrideForTest = ((_) async => false)
      ..resolveHistoryClearedMetaOverrideForTest = ((_) async => (
        isKnown: true,
        historyClearedAt: null,
      ))
      ..resolveProfileNameOverrideForTest = ((uid) async =>
          uid == 'u-budi' ? 'Budi' : (uid == 'u-ani' ? 'Ani' : 'Teman'));
    addTearDown(container.dispose);
    return (
      container: container,
      listener: listener,
      supa: supa,
      auth: auth,
      autoLock: autoLock,
      prefs: prefs,
      stealth: stealth,
      callOverlay: callOverlay,
      repo: repo,
    );
  }

  group('Target A — Reaksi menempel bubble & aturan counter grup-saja', () {
    testWidgets('reaksi_pill_menempel_sudut_bawah_bubble_masuk_dan_keluar',
        (tester) async {
      // 1. Pesan masuk di chat privat 1:1 (tanpa angka)
      final msgIn = _msg(
        id: 'm-in',
        senderId: 'bob',
        content: 'Pesan masuk',
        reactions: const {'👍': ['bob', 'me']},
      );
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('in-private'),
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: msgIn,
                isMe: false,
                isGroup: false,
                onReact: (_, _) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final inBubbleRect = tester.getRect(find.byType(ThemedBubbleContainer));
      final inReactionRect = tester.getRect(find.byType(PopReaction));
      expect(inReactionRect.overlaps(inBubbleRect), isTrue);
      expect(inReactionRect.left, greaterThanOrEqualTo(inBubbleRect.left));
      // Chat privat 1:1: cukup emoji tanpa angka counter!
      expect(find.text('👍'), findsOneWidget);
      expect(find.text('👍 2'), findsNothing);

      // 2. Pesan keluar di chat grup (ada angka counter)
      final msgOut = _msg(
        id: 'm-out',
        senderId: 'me',
        content: 'Pesan keluar grup',
        reactions: const {'🔥': ['bob', 'ani']},
      );
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('out-group'),
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: msgOut,
                isMe: true,
                isGroup: true,
                onReact: (_, _) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final outBubbleRect = tester.getRect(find.byType(ThemedBubbleContainer));
      final outReactionRect = tester.getRect(find.byType(PopReaction));
      expect(outReactionRect.overlaps(outBubbleRect), isTrue);
      expect(outReactionRect.right, lessThanOrEqualTo(outBubbleRect.right));
      // Chat grup: counter angka wajib tampil!
      expect(find.text('🔥 2'), findsOneWidget);

      // 3. Tema Comic: privat 1:1 tanpa angka, grup dengan angka
      SharedPreferences.setMockInitialValues({
        'mekaar_chat_theme_pref': jsonEncode(ChatThemePreference.comic.toJson()),
      });
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('comic-private'),
          overrides: [
            chatThemeProvider.overrideWith(
              (_) => _FixedChatThemeNotifier(ChatThemePreference.comic),
            ),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: msgIn,
                isMe: false,
                isGroup: false,
                onReact: (_, _) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('👍'), findsOneWidget);
      expect(find.text('2'), findsNothing);
    });

    testWidgets('reaksi_pill_tidak_menimpa_pesan_berikutnya_grup_rapat',
        (tester) async {
      final m1 = _msg(
        id: 'm-g1',
        senderId: 'bob',
        content: 'Pesan pertama tergrup',
        reactions: const {'❤️': ['u1', 'u2']},
      );
      final m2 = _msg(
        id: 'm-g2',
        senderId: 'bob',
        content: 'Pesan kedua rapat',
      );
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ChatBubble(
                    key: const ValueKey('first-bubble'),
                    message: m1,
                    isMe: false,
                    isGroup: true,
                    isGroupedWithNext: true,
                  ),
                  ChatBubble(
                    key: const ValueKey('second-bubble'),
                    message: m2,
                    isMe: false,
                    isGroup: true,
                    isGroupedWithPrevious: true,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final firstReactionRect = tester.getRect(
        find.descendant(
          of: find.byKey(const ValueKey('first-bubble')),
          matching: find.byType(PopReaction),
        ),
      );
      final secondBubbleRect = tester.getRect(
        find.descendant(
          of: find.byKey(const ValueKey('second-bubble')),
          matching: find.byType(ThemedBubbleContainer),
        ),
      );
      expect(
        firstReactionRect.bottom,
        lessThanOrEqualTo(secondBubbleRect.top + 0.01),
      );
    });

    testWidgets('reaksi_banyak_emoji_wrap_dalam_lebar_bubble_360dp_textscaler_1_3',
        (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final manyReactions = {
        '👍': ['u1'],
        '❤️': ['u1', 'u2'],
        '😂': ['u3'],
        '🔥': ['u1', 'u2', 'u3'],
        '👏': ['u2'],
        '😮': ['u3'],
        '🙏': ['u1'],
      };
      final msg = _msg(
        id: 'm-wrap',
        senderId: 'bob',
        content: 'Pesan dengan banyak reaksi emoji sekaligus',
        reactions: manyReactions,
      );

      for (final preset in [
        ChatThemePreference.mekaar,
        ChatThemePreference.comic,
        ChatThemePreference.mecha,
      ]) {
        for (final brightness in [Brightness.light, Brightness.dark]) {
          await tester.pumpWidget(
            ProviderScope(
              key: ValueKey('wrap-${preset.preset.name}-${brightness.name}'),
              overrides: [
                chatThemeProvider.overrideWith(
                  (_) => _FixedChatThemeNotifier(preset),
                ),
              ],
              child: MaterialApp(
                theme: brightness == Brightness.dark
                    ? ThemeData.dark()
                    : ThemeData.light(),
                home: MediaQuery(
                  data: const MediaQueryData(
                    size: Size(360, 800),
                    textScaler: TextScaler.linear(1.3),
                  ),
                  child: Scaffold(
                    body: ChatBubble(
                      message: msg,
                      isMe: false,
                      isGroup: true,
                      showSenderAvatar: true,
                      senderName: 'Budi',
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
          final stripRect = tester.getRect(find.byType(ReactionsStrip));
          expect(stripRect.left, greaterThanOrEqualTo(0.0));
          expect(stripRect.right, lessThanOrEqualTo(360.0));
        }
      }
    });

    testWidgets('reaksi_pill_avatar_grup_dan_frameless_stiker', (tester) async {
      final grpMsg = _msg(
        id: 'm-avatar',
        senderId: 'bob',
        content: 'Dengan avatar grup',
        reactions: const {'👍': ['u1']},
      );
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('avatar-case'),
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: grpMsg,
                isMe: false,
                isGroup: true,
                showSenderAvatar: true,
                senderName: 'Bob',
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final avatarRect = tester.getRect(find.byType(Avatar));
      final reactionRect = tester.getRect(find.byType(PopReaction));
      expect(reactionRect.left, greaterThanOrEqualTo(avatarRect.right));

      // Stiker frameless ber-reaksi
      const stUrl = 'https://media.test/st-react.png';
      final stickerMsg = _msg(
        id: 'st-react-1',
        senderId: 'bob',
        type: MessageType.image,
        mediaUrl: stUrl,
        content: jsonEncode({'kind': 'sticker', 'key': ''}),
        reactions: const {'❤️': ['u1']},
      );
      registerLocalMedia(stickerMsg.id, tempImage, url: stUrl);
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('sticker-case'),
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: stickerMsg,
                isMe: false,
                isGroup: false,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(ReactionsStrip), findsOneWidget);
      expect(find.text('❤️'), findsOneWidget);
      expect(find.text('❤️ 1'), findsNothing);

      // Pesan terhapus tetap tanpa pill
      final deletedMsg = _msg(
        id: 'm-del',
        senderId: 'bob',
        content: 'terhapus',
        isDeleted: true,
        reactions: const {'👍': ['u1']},
      );
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('deleted-case'),
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                message: deletedMsg,
                isMe: false,
                isGroup: true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(ReactionsStrip), findsNothing);
    });
  });

  group('Target B — Label waktu frameless seragam & anti-tabrakan', () {
    testWidgets('label_waktu_emoji_biasa_dan_besar_sama_pill', (tester) async {
      const stUrl = 'https://media.test/st-time.png';
      const imgUrl = 'https://media.test/img-time.png';
      final stickerMsg = _msg(
        id: 'st-t-1',
        senderId: 'me',
        type: MessageType.image,
        mediaUrl: stUrl,
        content: jsonEncode({'kind': 'sticker', 'key': ''}),
      );
      final pureImgMsg = _msg(
        id: 'img-t-1',
        senderId: 'me',
        type: MessageType.image,
        mediaUrl: imgUrl,
        content: '',
      );
      registerLocalMedia(stickerMsg.id, tempImage, url: stUrl);
      registerLocalMedia(pureImgMsg.id, tempImage, url: imgUrl);

      final cases = [
        _msg(id: 'e1-in', senderId: 'bob', content: '😀'),
        _msg(id: 'e4-out', senderId: 'me', content: '😀😁😂🤣'),
        stickerMsg,
        pureImgMsg,
      ];

      BoxDecoration? baselineDeco;
      for (final m in cases) {
        await tester.pumpWidget(
          ProviderScope(
            key: ValueKey('pill-${m.id}'),
            child: MaterialApp(
              home: Scaffold(
                body: ChatBubble(
                  message: m,
                  isMe: m.senderId == 'me',
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final pillContainer = tester.widget<Container>(
          find.byKey(const Key('frameless_timestamp_pill_container')),
        );
        final deco = pillContainer.decoration! as BoxDecoration;
        expect(deco.color, MekaarColors.framelessTimestampBg);
        expect(deco.borderRadius, BorderRadius.circular(MekaarRadius.pill));
        baselineDeco ??= deco;
        expect(deco.color, baselineDeco.color);
        expect(deco.borderRadius, baselineDeco.borderRadius);
        if (m.senderId == 'me') {
          expect(
            find.descendant(
              of: find.byKey(const Key('frameless_timestamp_pill_container')),
              matching: find.byType(ReadReceiptIcon),
            ),
            findsOneWidget,
          );
        }
      }
    });

    testWidgets('label_waktu_pill_meta_utuh_dan_tidak_tabrakan_reaksi',
        (tester) async {
      final emojiMsg = _msg(
        id: 'e-meta-1',
        senderId: 'me',
        content: '🔥',
        isEdited: true,
        autoDeleteAt: DateTime.utc(2027, 1, 3, 10, 0),
        reactions: const {'👍': ['bob']},
      );
      const imgUrl = 'https://media.test/img-meta-1.png';
      final imgMsg = _msg(
        id: 'img-meta-1',
        senderId: 'me',
        type: MessageType.image,
        mediaUrl: imgUrl,
        content: '',
        isEdited: true,
        autoDeleteAt: DateTime.utc(2027, 1, 3, 10, 0),
        reactions: const {'❤️': ['bob']},
      );
      registerLocalMedia(imgMsg.id, tempImage, url: imgUrl);

      for (final brightness in [Brightness.light, Brightness.dark]) {
        for (final m in [emojiMsg, imgMsg]) {
          await tester.pumpWidget(
            ProviderScope(
              key: ValueKey('meta-${m.id}-${brightness.name}'),
              child: MaterialApp(
                theme: brightness == Brightness.dark
                    ? ThemeData.dark()
                    : ThemeData.light(),
                home: Scaffold(
                  body: ChatBubble(
                    message: m,
                    isMe: true,
                    isGroup: false,
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          final pillFinder = find.byKey(
            const Key('frameless_timestamp_pill_container'),
          );
          expect(pillFinder, findsOneWidget);
          expect(
            find.descendant(of: pillFinder, matching: find.text('diedit ')),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: pillFinder,
              matching: find.byIcon(SolarIconsOutline.stopwatch),
            ),
            findsOneWidget,
          );
          final timeRect = tester.getRect(pillFinder);
          final reactRect = tester.getRect(find.byType(PopReaction));
          expect(timeRect.overlaps(reactRect), isFalse);
        }
      }
    });
  });

  group('Target C — Notifikasi reaksi in-app & interleaving', () {
    test('notif_reaksi_v1_pesan_sendiri_banner_sekali', () async {
      final emitted = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => emitted.add(e);

      final h = buildNotifHarness(
        rooms: const [
          {'id': 'dm-1', 'isGroup': false},
          {'id': 'grp-1', 'isGroup': true, 'name': 'Tim Mekaar'},
        ],
      );

      // DM 1:1
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'm1', 'room_id': 'dm-1', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {
            'id': 'm1',
            'room_id': 'dm-1',
            'sender_id': 'u-me',
            'reactions': {'👍': ['u-budi']},
          },
        ),
      );
      await h.listener.lastPendingReactionForTest;

      // Grup
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'm2', 'room_id': 'grp-1', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {
            'id': 'm2',
            'room_id': 'grp-1',
            'sender_id': 'u-me',
            'reactions': {'🔥': ['u-ani']},
          },
        ),
      );
      await h.listener.lastPendingReactionForTest;

      expect(emitted.length, 2);
      expect(emitted[0]['title'], 'Budi');
      expect(emitted[0]['body'], contains('👍'));
      expect(emitted[0]['inAppOnly'], isTrue);
      expect(emitted[1]['title'], 'Tim Mekaar');
      expect(emitted[1]['body'], contains('Ani'));
      expect(emitted[1]['body'], contains('🔥'));
    });

    test('notif_reaksi_cabut_sendiri_dan_pesan_orang_lain_diam', () async {
      final emitted = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => emitted.add(e);
      final h = buildNotifHarness();

      // 1. Cabut reaksi
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'm1', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'👍': ['u-budi']}},
          newRecord: {'id': 'm1', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {}},
        ),
      );
      // 2. Reaksi sendiri (echo)
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'm2', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {'id': 'm2', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'👍': ['u-me']}},
        ),
      );
      // 3. Reaksi pada pesan orang lain di grup
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'm3', 'room_id': 'g1', 'sender_id': 'u-ani', 'reactions': {}},
          newRecord: {'id': 'm3', 'room_id': 'g1', 'sender_id': 'u-ani', 'reactions': {'❤️': ['u-budi']}},
        ),
      );
      // 4. oldRecord kosong
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: const {},
          newRecord: {'id': 'm4', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'❤️': ['u-budi']}},
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(emitted, isEmpty);
    });

    test('notif_reaksi_v2_event_baru_banner_tertunda_diam', () async {
      final emitted = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => emitted.add(e);
      final h = buildNotifHarness(
        rooms: const [{'id': 'dm-v2', 'isGroup': false}],
      );

      final targetMsg = _msg(id: 'v2-m1', roomId: 'dm-v2', senderId: 'u-me');
      final pendingStore = <String, ({
        String controlMessageId,
        String roomId,
        String targetId,
        String actorUserId,
        String rawJson,
      })>{};
      final localMsgs = <String, Message>{targetMsg.id: targetMsg};

      h.repo
        ..loadLocalMessageOverrideForTest = ((id) async => localMsgs[id])
        ..saveLocalMessageOverrideForTest = ((m) async {
          localMsgs[m.id] = m;
        })
        ..savePendingV2ControlEventOverrideForTest = (({
          required String controlMessageId,
          required String roomId,
          required String targetId,
          required String actorUserId,
          required String rawJson,
        }) async {
          pendingStore[controlMessageId] = (
            controlMessageId: controlMessageId,
            roomId: roomId,
            targetId: targetId,
            actorUserId: actorUserId,
            rawJson: rawJson,
          );
        })
        ..loadPendingV2ControlEventsOverrideForTest = (({
          required String roomId,
          required String targetId,
        }) async =>
            pendingStore.values
                .where((e) => e.roomId == roomId && e.targetId == targetId)
                .toList())
        ..deletePendingV2ControlEventOverrideForTest = ((id) async {
          pendingStore.remove(id);
        });

      // 1. Event langsung applied -> 1 banner
      final addEnv = V2AppendOnlyEnvelope.reaction(
        targetMessageId: targetMsg.id,
        emoji: '❤️',
        remove: false,
      );
      await h.repo.applyIncomingV2AppendOnlyControlEventForTest(
        roomId: 'dm-v2',
        actorUserId: 'u-budi',
        controlMessageId: 'ctrl-v2-1',
        rawJson: addEnv.encodeJson(),
      );
      await h.listener.lastPendingReactionForTest;
      expect(emitted.length, 1);
      expect(emitted.first['body'], contains('❤️'));

      // 2. Event remove -> 0 tambahan
      final remEnv = V2AppendOnlyEnvelope.reaction(
        targetMessageId: targetMsg.id,
        emoji: '❤️',
        remove: true,
      );
      await h.repo.applyIncomingV2AppendOnlyControlEventForTest(
        roomId: 'dm-v2',
        actorUserId: 'u-budi',
        controlMessageId: 'ctrl-v2-2',
        rawJson: remEnv.encodeJson(),
      );
      await Future<void>.delayed(Duration.zero);
      expect(emitted.length, 1);

      // 3. Event target-missing masuk pending -> lalu diterapkan belakangan -> 0 tambahan
      final missingEnv = V2AppendOnlyEnvelope.reaction(
        targetMessageId: 'v2-missing',
        emoji: '👏',
        remove: false,
      );
      await h.repo.applyIncomingV2AppendOnlyControlEventForTest(
        roomId: 'dm-v2',
        actorUserId: 'u-budi',
        controlMessageId: 'ctrl-v2-3',
        rawJson: missingEnv.encodeJson(),
      );
      final lateTarget = _msg(id: 'v2-missing', roomId: 'dm-v2', senderId: 'u-me');
      await h.repo.applyDurablePendingV2ControlEventsForMessage(lateTarget);
      await Future<void>.delayed(Duration.zero);
      expect(emitted.length, 1);
    });

    test('notif_reaksi_gerbang_senyap_vault_guest_kunci_panggilan', () async {
      final emitted = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => emitted.add(e);

      // A. Room muted -> 0
      final hMute = buildNotifHarness();
      hMute.listener.isRoomMutedOverrideForTest = (_) async => true;
      hMute.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'm1', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {'id': 'm1', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'👍': ['u-budi']}},
        ),
      );
      await hMute.listener.lastPendingReactionForTest;
      expect(emitted, isEmpty);

      // B. Group notifications off -> 0
      final hGrp = buildNotifHarness(
        rooms: const [{'id': 'g1', 'isGroup': true, 'name': 'Grup'}],
        groupNotifEnabled: false,
      );
      hGrp.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'm2', 'room_id': 'g1', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {'id': 'm2', 'room_id': 'g1', 'sender_id': 'u-me', 'reactions': {'👍': ['u-budi']}},
        ),
      );
      await hGrp.listener.lastPendingReactionForTest;
      expect(emitted, isEmpty);

      // C. Guest + vault cloaked -> 0 & no leak
      final hGuest = buildNotifHarness(
        isGuest: true,
        hiddenRoomIds: const {'v-room'},
      );
      hGuest.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'm3', 'room_id': 'v-room', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {'id': 'm3', 'room_id': 'v-room', 'sender_id': 'u-me', 'reactions': {'🔥': ['u-budi']}},
        ),
      );
      await hGuest.listener.lastPendingReactionForTest;
      expect(emitted, isEmpty);

      // D. Locked + enabled -> generic penuh tanpa nama/emoji
      final hLockOn = buildNotifHarness(isLocked: true, lockedEnabled: true);
      hLockOn.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'm4', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {'id': 'm4', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'🔥': ['u-budi']}},
        ),
      );
      await hLockOn.listener.lastPendingReactionForTest;
      expect(emitted.length, 1);
      expect(emitted.last['title'], 'Mekaar');
      expect(emitted.last['body'], 'Pesan baru masuk');
      expect(emitted.last['body'], isNot(contains('🔥')));
      expect(emitted.last['body'], isNot(contains('Budi')));
      emitted.clear();

      // E. Locked + disabled -> 0
      final hLockOff = buildNotifHarness(isLocked: true, lockedEnabled: false);
      hLockOff.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'm5', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {'id': 'm5', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'🔥': ['u-budi']}},
        ),
      );
      await hLockOff.listener.lastPendingReactionForTest;
      expect(emitted, isEmpty);

      // F. Panggilan aktif -> 0
      final hCall = buildNotifHarness();
      hCall.callOverlay.setActive(true);
      hCall.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'm6', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {'id': 'm6', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'👍': ['u-budi']}},
        ),
      );
      await hCall.listener.lastPendingReactionForTest;
      expect(emitted, isEmpty);

      // G. Stealth preview -> tanpa emoji
      final hStealth = buildNotifHarness(stealthEnabled: true);
      hStealth.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'm7', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {'id': 'm7', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'👍': ['u-budi']}},
        ),
      );
      await hStealth.listener.lastPendingReactionForTest;
      expect(emitted.length, 1);
      expect(emitted.last['body'], '••••••••');
    });

    test('notif_reaksi_guest_pra_cutoff_ditahan_pasca_cutoff_jalan',
        () async {
      // C29: gerbang cutoff reaksi berlaku sesi guest/decoy juga.
      final emitted = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => emitted.add(e);
      final cutoff = DateTime.utc(2027, 1, 2, 9);
      final h = buildNotifHarness(isGuest: true);
      h.listener.resolveHistoryClearedMetaOverrideForTest = (_) async =>
          (isKnown: true, historyClearedAt: cutoff);
      // Target pra-cutoff: nol emisi walau sesi guest.
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {
            'id': 'mg-pre',
            'room_id': 'r1',
            'sender_id': 'u-me',
            'created_at': '2027-01-02T08:00:00Z',
            'reactions': {},
          },
          newRecord: {
            'id': 'mg-pre',
            'room_id': 'r1',
            'sender_id': 'u-me',
            'created_at': '2027-01-02T08:00:00Z',
            'reactions': {'👍': ['u-budi']},
          },
        ),
      );
      await h.listener.lastPendingReactionForTest;
      expect(emitted, isEmpty);
      // Target pasca-cutoff: reaksi sah tetap terbit di sesi guest.
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {
            'id': 'mg-post',
            'room_id': 'r1',
            'sender_id': 'u-me',
            'created_at': '2027-01-02T10:00:00Z',
            'reactions': {},
          },
          newRecord: {
            'id': 'mg-post',
            'room_id': 'r1',
            'sender_id': 'u-me',
            'created_at': '2027-01-02T10:00:00Z',
            'reactions': {'👍': ['u-budi']},
          },
        ),
      );
      await h.listener.lastPendingReactionForTest;
      expect(emitted.length, 1);
    });

    test('notif_reaksi_beruntun_digabung_update_sama_tidak_ulang', () async {
      final emitted = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => emitted.add(e);
      final h = buildNotifHarness(
        coalesceWindow: const Duration(milliseconds: 80),
      );

      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'mc', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {'id': 'mc', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'👍': ['u-budi']}},
        ),
      );
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'mc', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'👍': ['u-budi']}},
          newRecord: {'id': 'mc', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'👍': ['u-budi'], '😂': ['u-ani']}},
        ),
      );
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'mc', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'👍': ['u-budi'], '😂': ['u-ani']}},
          newRecord: {'id': 'mc', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'👍': ['u-budi'], '😂': ['u-ani'], '🔥': ['u-budi']}},
        ),
      );
      await h.listener.lastPendingReactionForTest;
      expect(emitted.length, 1);
      expect(emitted.first['body'], contains('🔥'));

      // UPDATE ulang identik -> 0 tambahan
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'mc', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'🔥': ['u-budi']}},
          newRecord: {'id': 'mc', 'room_id': 'r1', 'sender_id': 'u-me', 'reactions': {'🔥': ['u-budi']}},
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(emitted.length, 1);
    });

    testWidgets('notif_reaksi_sedang_di_ruang_diam_ketuk_banner_buka_ruang',
        (tester) async {
      NotificationRoute? tappedRoute;
      NotificationService.setOnNotificationTapForTest(
        (r) => tappedRoute = r,
      );

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: AppNavigator.navigatorKey,
          home: const Scaffold(body: Center(child: Text('Daftar Chat'))),
        ),
      );

      final h = buildNotifHarness(
        rooms: const [{'id': 'dm-tap', 'isGroup': false}],
      );
      // 1. Sedang di ruang -> diam
      h.container.read(activeRoomIdProvider.notifier).state = 'dm-tap';
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'mt1', 'room_id': 'dm-tap', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {'id': 'mt1', 'room_id': 'dm-tap', 'sender_id': 'u-me', 'reactions': {'❤️': ['u-budi']}},
        ),
      );
      await tester.pump();
      expect(find.byType(MekaarInAppNotificationBanner), findsNothing);

      // 2. Keluar ruang -> banner tampil & ketuk membuka ruang
      h.container.read(activeRoomIdProvider.notifier).state = null;
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'mt2', 'room_id': 'dm-tap', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {'id': 'mt2', 'room_id': 'dm-tap', 'sender_id': 'u-me', 'reactions': {'❤️': ['u-budi']}},
        ),
      );
      await h.listener.lastPendingReactionForTest;
      await tester.pumpAndSettle();
      expect(find.byType(MekaarInAppNotificationBanner), findsOneWidget);
      await tester.tap(find.byType(MekaarInAppNotificationBanner));
      await tester.pumpAndSettle();
      expect(tappedRoute?.roomId, 'dm-tap');
    });

    test('interleaving_reaksi_tiba_saat_pengguna_buka_ruang_sama_diam', () async {
      final emitted = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => emitted.add(e);
      final h = buildNotifHarness(
        coalesceWindow: const Duration(milliseconds: 80),
      );
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'mi1', 'room_id': 'r-open', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {'id': 'mi1', 'room_id': 'r-open', 'sender_id': 'u-me', 'reactions': {'👍': ['u-budi']}},
        ),
      );
      // Pengguna membuka ruang di tengah coalescing
      h.container.read(activeRoomIdProvider.notifier).state = 'r-open';
      await h.listener.lastPendingReactionForTest;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(emitted, isEmpty);
    });

    test('interleaving_logout_atau_ganti_pin_tengah_proses_reaksi_diam', () async {
      final emitted = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => emitted.add(e);
      final h = buildNotifHarness(
        coalesceWindow: const Duration(milliseconds: 80),
      );
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'mi2', 'room_id': 'r-sec', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {'id': 'mi2', 'room_id': 'r-sec', 'sender_id': 'u-me', 'reactions': {'🔥': ['u-budi']}},
        ),
      );
      // Pengguna ganti sesi PIN / logout di tengah jendela
      h.supa.uid = 'u-other';
      h.auth.setAuthState(
        AuthState(user: null, unlockMode: AuthUnlockMode.decoy),
      );
      await h.listener.lastPendingReactionForTest;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(emitted, isEmpty);
    });

    test('interleaving_reaksi_v2_dan_update_v1_pesan_sama_tidak_dobel_banner',
        () async {
      final emitted = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => emitted.add(e);
      final h = buildNotifHarness();

      h.listener.handleV2ReactionEvent(
        IncomingReactionNotificationEvent(
          roomId: 'dm-dup',
          messageId: 'm-dup',
          targetOwnerId: 'u-me',
          reactorUserId: 'u-budi',
          emoji: '❤️',
          source: 'v2',
          occurredAtUtc: DateTime.utc(2027, 1, 2, 10, 0),
        ),
      );
      await h.listener.lastPendingReactionForTest;

      // UPDATE v1 untuk reaksi yang sama tiba belakangan -> dedup!
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {'id': 'm-dup', 'room_id': 'dm-dup', 'sender_id': 'u-me', 'reactions': {}},
          newRecord: {'id': 'm-dup', 'room_id': 'dm-dup', 'sender_id': 'u-me', 'reactions': {'❤️': ['u-budi']}},
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(emitted.length, 1);
    });

    test('notif_reaksi_gerbang_cutoff_pra_cutoff_dan_unknown_diam', () async {
      final emitted = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => emitted.add(e);
      final cutoff = DateTime.utc(2027, 1, 2, 9, 0);

      // 1. Metadata cutoff unknown -> diam
      final hUnknown = buildNotifHarness();
      hUnknown.listener.resolveHistoryClearedMetaOverrideForTest =
          (_) async => (isKnown: false, historyClearedAt: null);
      hUnknown.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {
            'id': 'mc-u',
            'room_id': 'r1',
            'sender_id': 'u-me',
            'created_at': cutoff.add(const Duration(minutes: 5)).toIso8601String(),
            'reactions': {},
          },
          newRecord: {
            'id': 'mc-u',
            'room_id': 'r1',
            'sender_id': 'u-me',
            'created_at': cutoff.add(const Duration(minutes: 5)).toIso8601String(),
            'reactions': {'👍': ['u-budi']},
          },
        ),
      );
      await hUnknown.listener.lastPendingReactionForTest;
      expect(emitted, isEmpty);

      // 2. Pesan pra-cutoff -> diam
      final hPre = buildNotifHarness();
      hPre.listener.resolveHistoryClearedMetaOverrideForTest =
          (_) async => (isKnown: true, historyClearedAt: cutoff);
      hPre.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {
            'id': 'mc-pre',
            'room_id': 'r1',
            'sender_id': 'u-me',
            'created_at': cutoff.subtract(const Duration(minutes: 1)).toIso8601String(),
            'reactions': {},
          },
          newRecord: {
            'id': 'mc-pre',
            'room_id': 'r1',
            'sender_id': 'u-me',
            'created_at': cutoff.subtract(const Duration(minutes: 1)).toIso8601String(),
            'reactions': {'🔥': ['u-budi']},
          },
        ),
      );
      await hPre.listener.lastPendingReactionForTest;
      expect(emitted, isEmpty);

      // 3. Pesan pasca-cutoff -> 1 banner
      hPre.listener.handleMessageChange(
        _updatePayload(
          oldRecord: {
            'id': 'mc-post',
            'room_id': 'r1',
            'sender_id': 'u-me',
            'created_at': cutoff.add(const Duration(minutes: 1)).toIso8601String(),
            'reactions': {},
          },
          newRecord: {
            'id': 'mc-post',
            'room_id': 'r1',
            'sender_id': 'u-me',
            'created_at': cutoff.add(const Duration(minutes: 1)).toIso8601String(),
            'reactions': {'❤️': ['u-budi']},
          },
        ),
      );
      await hPre.listener.lastPendingReactionForTest;
      expect(emitted.length, 1);
      expect(emitted.first['body'], contains('❤️'));
    });

    test('reaksi_pra_cutoff_tidak_meracuni_dedup_reaksi_sah', () async {
      final emitted = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => emitted.add(e);
      final cutoff = DateTime.utc(2027, 1, 2, 9, 0);
      final h = buildNotifHarness();
      Map<String, dynamic> rec(Map<String, dynamic> reactions) => {
        'id': 'mc-poison',
        'room_id': 'r1',
        'sender_id': 'u-me',
        'created_at': cutoff
            .add(const Duration(minutes: 5))
            .toIso8601String(),
        'reactions': reactions,
      };
      // 1. Metadata mengklaim pra-cutoff: diam DAN tanpa mutasi dedup.
      h.listener.resolveHistoryClearedMetaOverrideForTest =
          (_) async => (
            isKnown: true,
            historyClearedAt: cutoff.add(const Duration(hours: 1)),
          );
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: rec({}),
          newRecord: rec({
            '❤️': ['u-budi'],
          }),
        ),
      );
      await h.listener.lastPendingReactionForTest;
      expect(emitted, isEmpty);

      // 2. Reaksi sama terbukti pasca-cutoff: tetap banner (dedup
      //    tidak teracuni mutasi pra-gerbang).
      h.listener.resolveHistoryClearedMetaOverrideForTest =
          (_) async => (isKnown: true, historyClearedAt: cutoff);
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: rec({}),
          newRecord: rec({
            '❤️': ['u-budi'],
          }),
        ),
      );
      await h.listener.lastPendingReactionForTest;
      expect(emitted.length, 1);
      expect(emitted.first['body'], contains('❤️'));
    });

    test('reaksi_pra_cutoff_tidak_membatalkan_coalesce_sah', () async {
      final emitted = <Map<String, dynamic>>[];
      NotificationService.debugNotificationSink = (e) async => emitted.add(e);
      final cutoff = DateTime.utc(2027, 1, 2, 9, 0);
      final h = buildNotifHarness(
        coalesceWindow: const Duration(milliseconds: 60),
      );
      Map<String, dynamic> rec(Map<String, dynamic> reactions) => {
        'id': 'mc-coalesce',
        'room_id': 'r1',
        'sender_id': 'u-me',
        'created_at': cutoff
            .add(const Duration(minutes: 5))
            .toIso8601String(),
        'reactions': reactions,
      };
      // Reaksi sah masuk jendela coalesce.
      h.listener.resolveHistoryClearedMetaOverrideForTest =
          (_) async => (isKnown: true, historyClearedAt: cutoff);
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: rec({}),
          newRecord: rec({
            '❤️': ['u-budi'],
          }),
        ),
      );
      // Beri gerbang async kesempatan menempatkannya di coalesce.
      await Future<void>.delayed(const Duration(milliseconds: 10));
      // Reaksi pra-cutoff pesan sama tidak boleh membatalkan/mengganti
      // coalesce sah yang sedang menunggu.
      h.listener.resolveHistoryClearedMetaOverrideForTest =
          (_) async => (
            isKnown: true,
            historyClearedAt: cutoff.add(const Duration(hours: 1)),
          );
      h.listener.handleMessageChange(
        _updatePayload(
          oldRecord: rec({
            '❤️': ['u-budi'],
          }),
          newRecord: rec({
            '❤️': ['u-budi'],
            '🔥': ['u-ani'],
          }),
        ),
      );
      // Gerbang pra-cutoff selesai; pulihkan metadata sah sebelum
      // timer coalesce meledak agar gerbang emisi menilai keadaan sah.
      await Future<void>.delayed(const Duration(milliseconds: 10));
      h.listener.resolveHistoryClearedMetaOverrideForTest =
          (_) async => (isKnown: true, historyClearedAt: cutoff);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(emitted.length, 1);
      expect(emitted.first['body'], contains('❤️'));
    });
  });
}
