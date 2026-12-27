import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mekaar_chat/core/providers/time_tick_provider.dart';
import 'package:mekaar_chat/core/widgets/mekaar_snackbar.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/models/room_participant_preferences.dart';
import 'package:mekaar_chat/data/models/user_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/call_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/repositories/forwarding_protection_repository.dart';
import 'package:mekaar_chat/data/repositories/screen_protection_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/controllers/chat_screen_controller.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/providers/forwarding_protection_provider.dart';
import 'package:mekaar_chat/features/chat/providers/screen_protection_provider.dart';
import 'package:mekaar_chat/features/chat/screens/chat_screen.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';

class _FakeAuthRepository extends Fake implements AuthRepository {}

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier() : super(_FakeAuthRepository()) {
    final ts = DateTime.parse('2026-12-06T03:00:00Z');
    state = AuthState(
      profile: Profile(
        id: 'user_me',
        username: 'pengguna_uji',
        fullName: 'Pengguna Uji',
        displayName: 'Pengguna Uji',
        email: 'uji@example.com',
        pinHash: 'hash',
        createdAt: ts,
        updatedAt: ts,
      ),
      isPinSet: true,
      unlockMode: AuthUnlockMode.master,
    );
  }
}

class _FakeChatRoomsNotifier
    extends StateNotifier<AsyncValue<List<Map<String, dynamic>>>>
    implements ChatRoomsNotifier {
  _FakeChatRoomsNotifier() : super(const AsyncValue.data([]));

  @override
  Future<void> refreshRooms({bool forceLoading = false}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeChatActionsNotifier extends Fake implements ChatActionsNotifier {
  @override
  Future<void> markRoomRead(
    String roomId, {
    bool publishReceipt = true,
  }) async {}

  @override
  Future<void> stopLiveLocationShare({bool markEnded = true}) async {}

  @override
  bool canEdit(Message message, {required bool isGuardianRoom}) => false;

  @override
  String? getEditRestrictionReason(
    Message message, {
    required bool isGuardianRoom,
    DateTime? now,
  }) => 'Batas waktu edit pesan (30 menit) telah berakhir.';

  @override
  bool canForward(Message message, {bool forwardingProtectionActive = false}) =>
      true;
}

class _FakeCallRepository extends Fake implements CallRepository {}

class _FakeSupabaseService extends Fake implements SupabaseService {}

class _FakeBurnChatRepository extends Fake implements ChatRepository {
  @override
  Future<int> getRoomEncryptionVersion(String roomId) async => 0;

  final List<String> burnCalls = <String>[];
  final bool burnEnabled;

  _FakeBurnChatRepository({required this.burnEnabled});

  @override
  Future<
    ({
      int disappearingMinutes,
      bool burnOnExit,
      Map<String, dynamic>? scheduledWipe,
    })
  >
  getRoomPrivacySettings(String roomId) async {
    return (
      disappearingMinutes: 0,
      burnOnExit: burnEnabled,
      scheduledWipe: null,
    );
  }

  @override
  Future<bool> getRoomBurnOnExit(String roomId) async => burnEnabled;

  @override
  Future<RoomParticipantPreferences?> getRoomPreferences(String roomId) async =>
      null;

  @override
  Future<int> getRoomDisappearingMinutes(String roomId) async => 0;

  @override
  Future<int> getRoomDisappearingHours(String roomId) async => 0;

  @override
  Future<Map<String, dynamic>?> getRoomScheduledWipe(String roomId) async =>
      null;

  @override
  Future<RoomDeletionOutcome> executeRoomBurnOnExit(
    String roomId, {
    Future<void> Function(String roomId)? rpcOverride,
  }) async {
    burnCalls.add(roomId);
    return RoomDeletionOutcome.completed;
  }

  @override
  Future<void> updateLastSeen() async {}

  @override
  Future<DateTime?> getLastSeen(String userId) async => null;

  @override
  Future<DateTime?> getOtherParticipantLastRead(String roomId) async => null;

  @override
  Future<DateTime?> getMyLastRead(String roomId) async => null;

  @override
  Future<int> purgeExpiredMessages({String? targetRoomId}) async => 0;

  @override
  Future<void> markRoomRead(
    String roomId, {
    bool publishReceipt = true,
  }) async {}

  @override
  bool canForwardMessage(
    Message message, {
    bool forwardingProtectionActive = false,
  }) => true;

  @override
  bool canEditMessage(
    Message message, {
    required bool isGuardianRoom,
    DateTime? now,
  }) => true;
}

class _FakeChatThemeNotifier extends ChatThemeNotifier {
  _FakeChatThemeNotifier() {
    state = const AsyncValue.data(ChatThemePreference());
  }
}

class _FakeE2eeRoomStatusNotifier extends E2eeRoomStatusNotifier {
  _FakeE2eeRoomStatusNotifier(super.roomId) {
    state = E2eeRoomStatus.ready;
  }

  @override
  Future<void> initializeRoomSecurity({
    bool isGroup = false,
    int encryptionVersion = 0,
    String? peerUserId,
  }) async {
    state = E2eeRoomStatus.ready;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await initializeDateFormatting('id_ID', null);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Batch 1 Audit UX — A1 Burn-on-Exit Lifecycle & Copy', () {
    testWidgets(
      'A1: transisi lifecycle inactive lalu paused pada room burn TIDAK memicu executeRoomBurnOnExit, tetapi pop/keluar room memicunya tepat 1x',
      (tester) async {
        const roomId = 'room_burn_a1';
        final fakeRepo = _FakeBurnChatRepository(burnEnabled: true);
        final ts = DateTime.parse('2026-12-06T10:00:00Z');
        final initialMessages = [
          Message(
            id: 'msg_burn_1',
            roomId: roomId,
            senderId: 'user_other',
            content: 'Pesan sensitif burn',
            type: MessageType.text,
            createdAt: ts,
            updatedAt: ts,
          ),
        ];

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((ref) => _FakeAuthNotifier()),
              chatActionsProvider.overrideWithValue(_FakeChatActionsNotifier()),
              chatRoomsProvider.overrideWith((ref) => _FakeChatRoomsNotifier()),
              callRepositoryProvider.overrideWithValue(_FakeCallRepository()),
              chatRepositoryProvider.overrideWithValue(fakeRepo),
              chatMessagesProvider(
                roomId,
              ).overrideWith((ref) => Stream.value(initialMessages)),
              roomScreenProtectionProvider(roomId).overrideWith(
                (ref) => Stream.value(const RoomScreenProtection.failClosed()),
              ),
              roomForwardingProtectionProvider(roomId).overrideWith(
                (ref) => Stream.value(const RoomForwardingProtection.failClosed()),
              ),
              chatThemeProvider.overrideWith((ref) => _FakeChatThemeNotifier()),
              e2eeRoomStatusProvider(
                roomId,
              ).overrideWith((ref) => _FakeE2eeRoomStatusNotifier(roomId)),
              timeTickProvider.overrideWith(
                (ref) => Stream.value(DateTime.parse('2026-12-06T10:01:00Z')),
              ),
            ],
            child: MaterialApp(
              home: Builder(
                builder: (homeCtx) => Scaffold(
                  body: ElevatedButton(
                    onPressed: () {
                      Navigator.of(homeCtx).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const ChatScreen(
                            chatId: roomId,
                            chatName: 'Room Burn',
                            chatAvatar: 'B',
                            isGroup: false,
                          ),
                        ),
                      );
                    },
                    child: const Text('Buka Room'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Buka Room'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // 1. Simulasikan tarik notification shade (inactive) lalu pindah aplikasi (hidden -> paused)
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();

        expect(
          fakeRepo.burnCalls,
          isEmpty,
          reason:
              'inactive dan paused tidak boleh memicu executeRoomBurnOnExit.',
        );

        // 2. Simulasikan keluar room sesungguhnya via Navigator pop
        final chatFinder = find.byType(ChatScreen);
        expect(chatFinder, findsOneWidget);
        final navigator = Navigator.of(tester.element(chatFinder));
        navigator.pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        expect(
          fakeRepo.burnCalls,
          equals(<String>[roomId]),
          reason:
              'Keluar room via back/pop harus memicu executeRoomBurnOnExit tepat 1x.',
        );
      },
    );

    testWidgets(
      'A1: ChatScreenController.triggerBurnOnExit bersifat idempoten walau dipanggil berulang',
      (tester) async {
        const roomId = 'room_burn_ctrl';
        final fakeRepo = _FakeBurnChatRepository(burnEnabled: true);
        final focusNode = FocusNode();
        final lastSeen = ValueNotifier<DateTime?>(null);
        ChatScreenController? controller;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              chatRepositoryProvider.overrideWithValue(fakeRepo),
            ],
            child: MaterialApp(
              home: Consumer(
                builder: (context, ref, _) {
                  controller ??= ChatScreenController(
                    chatId: roomId,
                    ref: ref,
                    composerFocusNode: focusNode,
                    isKeyboardVisible: () => false,
                    isMounted: () => true,
                    otherLastSeenNotifier: lastSeen,
                  );
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        );

        await controller!.loadRoomSettings();
        controller!.pauseBackgroundTimers();
        controller!.resumeBackgroundTimers();
        expect(fakeRepo.burnCalls, isEmpty);

        await controller!.triggerBurnOnExit();
        await controller!.triggerBurnOnExit();
        expect(fakeRepo.burnCalls, equals(<String>[roomId]));

        controller!.dispose();
        focusNode.dispose();
        lastSeen.dispose();
      },
    );

    test(
      'A1: Copy UI & README selaras dengan pemicu "meninggalkan ruangan ini"',
      () {
        final sheetSource = File(
          'lib/features/chat/widgets/chat_room_privacy_sheet.dart',
        ).readAsStringSync();
        final readmeSource = File('README.md').readAsStringSync();

        expect(sheetSource, contains('meninggalkan ruangan ini'));
        expect(readmeSource, contains('meninggalkan ruangan ini'));
      },
    );
  });

  group('Batch 1 Audit UX — A2, B2, B3, B4 Guards', () {
    test(
      'A2: resolveFailedSendRecovery memulihkan ke composer bila kosong, dan membuffer teks gagal bila composer sudah berisi teks lain',
      () {
        // 1. Composer kosong -> kembalikan perilaku lama (pulihkan ke composer)
        final emptyRecovery = resolveFailedSendRecovery(
          currentComposerText: '   ',
          failedText: 'Pesan gagal A',
          failedReplyMessage: null,
          failedIsViewOnce: true,
        );
        expect(emptyRecovery.restoredToComposer, isTrue);
        expect(emptyRecovery.buffered, isNull);

        // 2. Composer berisi teks baru B -> jangan timpa B, simpan A di buffer
        final nonEmptyRecovery = resolveFailedSendRecovery(
          currentComposerText: 'Sedang mengetik pesan B',
          failedText: 'Pesan gagal A',
          failedReplyMessage: null,
          failedIsViewOnce: true,
        );
        expect(nonEmptyRecovery.restoredToComposer, isFalse);
        expect(nonEmptyRecovery.buffered?.text, equals('Pesan gagal A'));
        expect(nonEmptyRecovery.buffered?.isViewOnce, isTrue);

        // 3. Gagal berikutnya saat buffer sudah berisi A -> gabungkan dengan newline
        final chainedRecovery = resolveFailedSendRecovery(
          currentComposerText: 'Sedang mengetik pesan C',
          failedText: 'Pesan gagal B',
          failedReplyMessage: null,
          failedIsViewOnce: false,
          existingBuffer: nonEmptyRecovery.buffered,
        );
        expect(chainedRecovery.restoredToComposer, isFalse);
        expect(
          chainedRecovery.buffered?.text,
          equals('Pesan gagal A\nPesan gagal B'),
        );
      },
    );

    testWidgets(
      'A2 & B2: MekaarSnackbar.error mendukung aksi Pulihkan dan MekaarSnackbar.warning menampilkan peringatan edit kedaluwarsa',
      (tester) async {
        var restoredTapped = false;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Column(
                  children: [
                    ElevatedButton(
                      onPressed: () {
                        MekaarSnackbar.error(
                          ctx,
                          'Gagal mengirim pesan. Teks gagal tersimpan sementara.',
                          actionLabel: 'Pulihkan',
                          onAction: () => restoredTapped = true,
                        );
                      },
                      child: const Text('Trigger A2'),
                    ),
                    ElevatedButton(
                      onPressed: () {
                        final repo = ChatRepository(_FakeSupabaseService());
                        final createdAt = DateTime.parse('2026-12-06T10:00:00Z');
                        final now = DateTime.parse('2026-12-06T10:31:00Z');
                        final msg = Message(
                          id: 'm1',
                          roomId: 'r1',
                          senderId: 'u1',
                          content: 'Teks edit terlambat',
                          type: MessageType.text,
                          createdAt: createdAt,
                          updatedAt: createdAt,
                        );
                        final reason = repo.getEditRestrictionReason(
                          msg,
                          isGuardianRoom: false,
                          now: now,
                        );
                        MekaarSnackbar.warning(
                          ctx,
                          '$reason Teks tetap tersimpan di kolom ketik dan dapat dikirim sebagai pesan baru.',
                        );
                      },
                      child: const Text('Trigger B2'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Trigger A2'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('Pulihkan'), findsOneWidget);
        await tester.tap(find.text('Pulihkan'));
        await tester.pump();
        expect(restoredTapped, isTrue);

        await tester.tap(find.text('Trigger B2'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(
          find.textContaining('Batas waktu edit pesan (30 menit) telah berakhir.'),
          findsOneWidget,
        );
        expect(
          find.textContaining('Teks tetap tersimpan di kolom ketik'),
          findsOneWidget,
        );
      },
    );

    test(
      'B3: resolveChatBackAction mengeksekusi prioritas emoji -> seleksi -> pencarian -> reply -> edit -> pop',
      () {
        expect(
          resolveChatBackAction(
            isEmojiPickerOpen: true,
            isSelectionMode: true,
            isSearching: true,
            hasReplyMessage: true,
            hasEditingMessage: true,
          ),
          equals(ChatBackAction.closeEmoji),
        );
        expect(
          resolveChatBackAction(
            isEmojiPickerOpen: false,
            isSelectionMode: true,
            isSearching: true,
            hasReplyMessage: true,
            hasEditingMessage: true,
          ),
          equals(ChatBackAction.clearSelection),
        );
        expect(
          resolveChatBackAction(
            isEmojiPickerOpen: false,
            isSelectionMode: false,
            isSearching: true,
            hasReplyMessage: true,
            hasEditingMessage: true,
          ),
          equals(ChatBackAction.closeSearch),
        );
        expect(
          resolveChatBackAction(
            isEmojiPickerOpen: false,
            isSelectionMode: false,
            isSearching: false,
            hasReplyMessage: true,
            hasEditingMessage: true,
          ),
          equals(ChatBackAction.cancelReply),
        );
        expect(
          resolveChatBackAction(
            isEmojiPickerOpen: false,
            isSelectionMode: false,
            isSearching: false,
            hasReplyMessage: false,
            hasEditingMessage: true,
          ),
          equals(ChatBackAction.cancelEdit),
        );
        expect(
          resolveChatBackAction(
            isEmojiPickerOpen: false,
            isSelectionMode: false,
            isSearching: false,
            hasReplyMessage: false,
            hasEditingMessage: false,
          ),
          equals(ChatBackAction.allowPop),
        );
      },
    );

    test(
      'B4: ambang scroll/FAB disatukan ke 120 px tanpa dead-zone 120–200 px dan muncul bila ada pesan baru',
      () {
        expect(kChatNearBottomThresholdPx, equals(120.0));

        // 150 px dari bawah tanpa pesan baru -> FAB tetap tampil (tidak ada dead-zone)
        expect(
          shouldShowChatScrollToBottomButton(
            pixels: 150,
            minScrollExtent: 0,
            newMessageCount: 0,
          ),
          isTrue,
        );

        // Tepat 120 px -> tampil; 119.9 px -> tersembunyi bila badge 0
        expect(
          shouldShowChatScrollToBottomButton(
            pixels: 120,
            minScrollExtent: 0,
            newMessageCount: 0,
          ),
          isTrue,
        );
        expect(
          shouldShowChatScrollToBottomButton(
            pixels: 119.9,
            minScrollExtent: 0,
            newMessageCount: 0,
          ),
          isFalse,
        );

        // Di bawah 120 px tetapi ada pesan baru > 0 -> FAB tampil membawa badge
        expect(
          shouldShowChatScrollToBottomButton(
            pixels: 100,
            minScrollExtent: 0,
            newMessageCount: 1,
          ),
          isTrue,
        );
      },
    );
  });
}
