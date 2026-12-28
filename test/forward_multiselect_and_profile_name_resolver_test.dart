import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/core/utils/profile_name_resolver.dart';
import 'package:mekaar_chat/core/widgets/mekaar_bottom_sheet.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/models/user_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/repositories/forwarding_protection_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/forwarding_protection_provider.dart';
import 'package:mekaar_chat/features/chat/screens/my_qr_screen.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_forward_sheet.dart';
import 'package:mekaar_chat/features/settings/screens/profile_screen.dart';
import 'package:mekaar_chat/features/settings/widgets/account_snippet_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAuthRepository extends Fake implements AuthRepository {}

class _FakeSupabaseService extends Fake implements SupabaseService {
  final String? uid;
  _FakeSupabaseService(this.uid);

  @override
  String? get currentUserId => uid;
}

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier(super.repo, AuthState initialState) {
    state = initialState;
  }

  String? lastUpdatedDisplayName;

  @override
  Future<void> updateDisplayName(String displayName) async {
    lastUpdatedDisplayName = displayName;
    final p = state.profile;
    if (p != null) {
      state = state.copyWith(
        profile: p.copyWith(displayName: displayName),
      );
    }
  }
}

class _FakeChatRoomsNotifier extends ChatRoomsNotifier {
  _FakeChatRoomsNotifier(List<Map<String, dynamic>> rooms)
      : super(ChatRepository(SupabaseService())) {
    state = AsyncValue.data(rooms);
  }
}

class _FakeForwardingActions extends Fake implements ChatActionsNotifier {
  final Future<void> Function(Message msg, String targetRoomId)? onForward;
  final List<({String targetId, String msgId})> calls = [];

  _FakeForwardingActions({this.onForward});

  @override
  bool canForward(Message message, {bool forwardingProtectionActive = false}) {
    return !forwardingProtectionActive && !message.isViewOnce && !message.isDeleted;
  }

  @override
  Future<void> forwardMessage(Message message, String roomId) async {
    calls.add((targetId: roomId, msgId: message.id));
    if (onForward != null) {
      await onForward!(message, roomId);
    }
  }
}

class _FakeRoomForwardingController {
  bool effective;
  _FakeRoomForwardingController({this.effective = false});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Message buildMsg(String id, DateTime createdAt) => Message(
        id: id,
        roomId: 'room_origin',
        senderId: 'me',
        content: 'Halo $id',
        type: MessageType.text,
        createdAt: createdAt,
        updatedAt: createdAt,
      );

  Future<void> openForwardSheet(
    WidgetTester tester, {
    required List<Map<String, dynamic>> rooms,
    required List<Message> messages,
    required _FakeForwardingActions actions,
    required _FakeRoomForwardingController protection,
    VoidCallback? onForwardCompleted,
    SessionVisibilityGate? gate,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          chatRoomsProvider.overrideWith((_) => _FakeChatRoomsNotifier(rooms)),
          chatActionsProvider.overrideWithValue(actions),
          roomForwardingProtectionProvider('room_origin').overrideWith(
            (_) => Stream.value(
              RoomForwardingProtection(
                effective: protection.effective,
                callerEnabled: protection.effective,
                protectorCount: protection.effective ? 1 : 0,
                participantCount: 2,
                lastChange: null,
              ),
            ),
          ),
          if (gate != null) sessionVisibilityGateProvider.overrideWithValue(gate),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => ElevatedButton(
                key: const ValueKey('open_sheet'),
                onPressed: () {
                  unawaited(
                    ChatForwardSheet.show(
                      context,
                      ref: ref,
                      currentRoomId: 'room_origin',
                      messages: messages,
                      onForwardCompleted: onForwardCompleted,
                    ),
                  );
                },
                child: const Text('Buka'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('open_sheet')));
    await tester.pumpAndSettle();
  }

  group('Tugas A — ChatForwardSheet multi-select', () {
    testWidgets(
      'regresi_teruskan_satu_tujuan_per_proses: memilih dua tujuan mengirim ke keduanya tanpa membuka ulang',
      (tester) async {
        final actions = _FakeForwardingActions();
        final protection = _FakeRoomForwardingController();
        var completedCount = 0;

        final mLater = buildMsg('m2', DateTime.utc(2026, 12, 29, 10, 2));
        final mEarlier = buildMsg('m1', DateTime.utc(2026, 12, 29, 10, 1));

        await openForwardSheet(
          tester,
          rooms: const [
            {'id': 'room_origin', 'name': 'Asal', 'avatar': 'A'},
            {'id': 'r1', 'name': 'Budi', 'avatar': 'B'},
            {'id': 'r2', 'name': 'Grup Keluarga', 'avatar': 'G', 'isGroup': true},
            {'id': 'r3', 'name': 'Citra', 'avatar': 'C'},
          ],
          messages: [mLater, mEarlier],
          actions: actions,
          protection: protection,
          onForwardCompleted: () => completedCount++,
        );

        // Awalnya N = 0, tombol nonaktif.
        expect(find.text('Teruskan ke 0 obrolan'), findsOneWidget);
        final initialBtn = tester.widget<FilledButton>(
          find.byKey(const ValueKey('forward_submit_button')),
        );
        expect(initialBtn.onPressed, isNull);

        // Toggle Citra dulu lalu Budi (urutan kirim wajib mengikuti urutan tampil: Budi -> Citra).
        await tester.tap(find.byKey(const ValueKey('forward_target_r3')));
        await tester.pump();
        expect(find.text('Teruskan ke 1 obrolan'), findsOneWidget);
        expect(actions.calls, isEmpty);

        await tester.tap(find.byKey(const ValueKey('forward_target_r1')));
        await tester.pump();
        expect(find.text('Teruskan ke 2 obrolan'), findsOneWidget);
        expect(actions.calls, isEmpty);

        // Kirim sekali untuk keduanya.
        await tester.tap(find.byKey(const ValueKey('forward_submit_button')));
        await tester.pumpAndSettle();

        expect(
          actions.calls,
          [
            (targetId: 'r1', msgId: 'm1'),
            (targetId: 'r1', msgId: 'm2'),
            (targetId: 'r3', msgId: 'm1'),
            (targetId: 'r3', msgId: 'm2'),
          ],
        );
        expect(completedCount, 1);
        expect(find.text('2 pesan diteruskan ke 2 obrolan'), findsOneWidget);
      },
    );

    testWidgets(
      'toggle batal pilih mengembalikan N = 0 dan menonaktifkan tombol',
      (tester) async {
        final actions = _FakeForwardingActions();
        await openForwardSheet(
          tester,
          rooms: const [
            {'id': 'r1', 'name': 'Budi', 'avatar': 'B'},
          ],
          messages: [buildMsg('m1', DateTime.utc(2026, 12, 29, 10, 0))],
          actions: actions,
          protection: _FakeRoomForwardingController(),
        );

        await tester.tap(find.byKey(const ValueKey('forward_target_r1')));
        await tester.pump();
        expect(find.text('Teruskan ke 1 obrolan'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('forward_target_r1')));
        await tester.pump();
        expect(find.text('Teruskan ke 0 obrolan'), findsOneWidget);
        final btn = tester.widget<FilledButton>(
          find.byKey(const ValueKey('forward_submit_button')),
        );
        expect(btn.onPressed, isNull);
        expect(actions.calls, isEmpty);
      },
    );

    testWidgets(
      'sebagian gagal tetap kirim ke tujuan lain, snackbar jujur, onForwardCompleted dipanggil',
      (tester) async {
        var completed = 0;
        final actions = _FakeForwardingActions(
          onForward: (_, targetId) async {
            if (targetId == 'r2') {
              throw StateError('tujuan hilang');
            }
          },
        );
        await openForwardSheet(
          tester,
          rooms: const [
            {'id': 'r1', 'name': 'Budi', 'avatar': 'B'},
            {'id': 'r2', 'name': 'Hilang', 'avatar': 'H'},
            {'id': 'r3', 'name': 'Citra', 'avatar': 'C'},
          ],
          messages: [buildMsg('m1', DateTime.utc(2026, 12, 29, 10, 0))],
          actions: actions,
          protection: _FakeRoomForwardingController(),
          onForwardCompleted: () => completed++,
        );

        await tester.tap(find.byKey(const ValueKey('forward_target_r1')));
        await tester.tap(find.byKey(const ValueKey('forward_target_r2')));
        await tester.tap(find.byKey(const ValueKey('forward_target_r3')));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('forward_submit_button')));
        await tester.pumpAndSettle();

        expect(completed, 1);
        expect(find.text('Teruskan ke 2 obrolan berhasil, 1 gagal'), findsOneWidget);
      },
    );

    testWidgets(
      'gagal total tidak memanggil onForwardCompleted dan menampilkan pesan error',
      (tester) async {
        var completed = 0;
        final actions = _FakeForwardingActions(
          onForward: (_, _) async => throw StateError('offline'),
        );
        await openForwardSheet(
          tester,
          rooms: const [
            {'id': 'r1', 'name': 'Budi', 'avatar': 'B'},
          ],
          messages: [buildMsg('m1', DateTime.utc(2026, 12, 29, 10, 0))],
          actions: actions,
          protection: _FakeRoomForwardingController(),
          onForwardCompleted: () => completed++,
        );

        await tester.tap(find.byKey(const ValueKey('forward_target_r1')));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('forward_submit_button')));
        await tester.pumpAndSettle();

        expect(completed, 0);
        expect(find.text('Gagal meneruskan pesan.'), findsOneWidget);
      },
    );

    testWidgets(
      'proteksi penerusan aktif membatalkan semua dengan 0 panggilan forwardMessage',
      (tester) async {
        var completed = 0;
        final actions = _FakeForwardingActions();
        await openForwardSheet(
          tester,
          rooms: const [
            {'id': 'r1', 'name': 'Budi', 'avatar': 'B'},
          ],
          messages: [buildMsg('m1', DateTime.utc(2026, 12, 29, 10, 0))],
          actions: actions,
          protection: _FakeRoomForwardingController(effective: true),
          onForwardCompleted: () => completed++,
        );

        await tester.tap(find.byKey(const ValueKey('forward_target_r1')));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('forward_submit_button')));
        await tester.pumpAndSettle();

        expect(actions.calls, isEmpty);
        expect(completed, 0);
        expect(
          find.text('Penerusan pesan dibatasi di obrolan ini.'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'interleaving: ketuk ganda dan upaya tutup/geser selama forward lambat tertahan',
      (tester) async {
        final completer = Completer<void>();
        final actions = _FakeForwardingActions(
          onForward: (_, _) => completer.future,
        );
        await openForwardSheet(
          tester,
          rooms: const [
            {'id': 'r1', 'name': 'Budi', 'avatar': 'B'},
            {'id': 'r2', 'name': 'Citra', 'avatar': 'C'},
          ],
          messages: [buildMsg('m1', DateTime.utc(2026, 12, 29, 10, 0))],
          actions: actions,
          protection: _FakeRoomForwardingController(),
        );

        await tester.tap(find.byKey(const ValueKey('forward_target_r1')));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('forward_submit_button')));
        await tester.pump();

        // Tombol tutup header nonaktif saat mengirim.
        final closeBtn = tester.widget<IconButton>(
          find.byKey(MekaarBottomSheet.closeButtonKey),
        );
        expect(closeBtn.onPressed, isNull);

        // Ketuk ganda tombol kirim tidak menggandakan panggilan.
        await tester.tap(
          find.byKey(const ValueKey('forward_submit_button')),
          warnIfMissed: false,
        );
        // Coba geser sheet ke bawah selama pengiriman berjalan.
        await tester.drag(
          find.byKey(MekaarBottomSheet.dragHandleKey),
          const Offset(0, 300),
          warnIfMissed: false,
        );
        await tester.pump();
        expect(find.byKey(const ValueKey('forward_submit_button')), findsOneWidget);
        expect(actions.calls, hasLength(1));

        completer.complete();
        await tester.pumpAndSettle();
        expect(find.text('Pesan diteruskan ke Budi'), findsOneWidget);
      },
    );

    testWidgets('mode guest menyaring tujuan vault', (tester) async {
      final guestGate = SessionVisibilityGate(
        isGuest: true,
        isDuress: false,
        vaultedRoomIds: const {'vault_room'},
        vaultedUserIds: const {},
      );
      await openForwardSheet(
        tester,
        rooms: const [
          {'id': 'normal_room', 'name': 'Teman Biasa', 'avatar': 'T'},
          {'id': 'vault_room', 'name': 'Ruang Rahasia', 'avatar': 'R'},
        ],
        messages: [buildMsg('m1', DateTime.utc(2026, 12, 29, 10, 0))],
        actions: _FakeForwardingActions(),
        protection: _FakeRoomForwardingController(),
        gate: guestGate,
      );

      expect(find.text('Teman Biasa'), findsOneWidget);
      expect(find.text('Ruang Rahasia'), findsNothing);
    });
  });

  group('Tugas B — ProfileNameResolver & permukaan profil', () {
    test('matriks prioritas lengkap null/kosong/spasi/terisi', () {
      expect(
        ProfileNameResolver.resolve(
          alias: '  Alias  ',
          displayName: 'Disp',
          fullName: 'Full',
          username: 'user1',
        ),
        'Alias',
      );
      expect(
        ProfileNameResolver.resolve(
          alias: '   ',
          displayName: '  Disp  ',
          fullName: 'Full',
          username: 'user1',
        ),
        'Disp',
      );
      expect(
        ProfileNameResolver.resolve(
          displayName: '',
          fullName: '  Full  ',
          username: 'user1',
        ),
        'Full',
      );
      expect(
        ProfileNameResolver.resolve(
          displayName: '   ',
          fullName: '',
          username: '  budi_k  ',
        ),
        'budi_k',
      );
      expect(
        ProfileNameResolver.resolve(
          displayName: '   ',
          fullName: '  ',
          username: '  ',
          fallback: 'Seseorang',
        ),
        'Seseorang',
      );
      expect(
        ProfileNameResolver.fromMap(
          {'display_name': '  ', 'full_name': '', 'username': 'mika_id'},
          fallback: 'User',
        ),
        'mika_id',
      );

      final contact = ContactItem(
        id: 'c1',
        contactUserId: 'u1',
        username: 'citra_u',
        displayName: '   ',
        fullName: '',
        createdAt: DateTime.utc(2026, 12, 29),
      );
      expect(contact.effectiveName, 'citra_u');

      final profile = Profile(
        id: 'u2',
        username: 'budi_u',
        displayName: '',
        fullName: '  ',
        email: 'b@example.com',
        pinHash: 'h',
        createdAt: DateTime.utc(2026, 12, 29),
        updatedAt: DateTime.utc(2026, 12, 29),
      );
      expect(profile.effectiveName, 'budi_u');
    });

    testWidgets(
      'regresi_display_name_kosong_tampil_kosong: profil, kartu akun, dan QR menampilkan username',
      (tester) async {
        final repo = _FakeAuthRepository();
        final profile = Profile(
          id: 'u_empty',
          username: 'salma_id',
          displayName: '',
          fullName: '',
          email: 'salma@example.com',
          pinHash: 'h',
          createdAt: DateTime.utc(2026, 12, 29),
          updatedAt: DateTime.utc(2026, 12, 29),
        );
        final notifier = _FakeAuthNotifier(
          repo,
          AuthState(
            isLoading: false,
            profile: profile,
            unlockMode: AuthUnlockMode.master,
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              supabaseServiceProvider
                  .overrideWithValue(_FakeSupabaseService('u_empty')),
              authRepositoryProvider.overrideWithValue(repo),
              authProvider.overrideWith((_) => notifier),
            ],
            child: const MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: Column(
                    children: [
                      AccountSnippetCard(),
                      SizedBox(height: 500, child: ProfileScreen()),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('salma_id'), findsWidgets);
        expect(find.text('@salma_id'), findsWidgets);

        // Buka edit Nama → field harus kosong dan hintText = username.
        final editButtons = find.byTooltip('Ubah');
        await tester.tap(editButtons.first);
        await tester.pump();
        final tf = tester.widget<TextField>(find.byType(TextField).first);
        expect(tf.controller?.text, isEmpty);
        expect(tf.decoration?.hintText, 'salma_id');

        // Verifikasi QR menampilkan username tanpa @username ganda.
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              supabaseServiceProvider
                  .overrideWithValue(_FakeSupabaseService('u_empty')),
              authRepositoryProvider.overrideWithValue(repo),
              authProvider.overrideWith((_) => notifier),
            ],
            child: const MaterialApp(home: MyQrScreen()),
          ),
        );
        await tester.pump();
        expect(find.text('salma_id'), findsOneWidget);
        expect(find.text('@salma_id'), findsNothing);
      },
    );

    test('struktural: tidak ada rantai fallback manual tersisa di berkas Tugas B', () {
      const files = [
        'lib/features/settings/screens/profile_screen.dart',
        'lib/features/settings/widgets/account_snippet_card.dart',
        'lib/features/chat/screens/my_qr_screen.dart',
        'lib/data/repositories/chat_request_repository.dart',
        'lib/features/chat/providers/call_invitation_listener.dart',
        'lib/features/chat/screens/chat_screen.dart',
        'lib/features/chat/screens/create_group_details_screen.dart',
        'lib/features/chat/screens/create_group_select_members_screen.dart',
        'lib/features/chat/screens/group_details_screen.dart',
        'lib/features/chat/widgets/add_contact_sheet.dart',
        'lib/data/repositories/sos_repository.dart',
        'lib/features/chat/providers/message_notification_listener.dart',
        'lib/features/chat/providers/sos_alert_listener.dart',
        'lib/features/settings/screens/blocked_list_screen.dart',
        'lib/features/guardian/screens/qr_scan_screen.dart',
      ];
      for (final path in files) {
        final content = File(path).readAsStringSync();
        expect(content, isNot(contains('displayName ??')), reason: path);
        expect(
          content,
          isNot(contains("display_name'] as String?)?.isNotEmpty")),
          reason: path,
        );
        expect(content, contains('ProfileNameResolver'), reason: path);
      }

      // Pastikan Navigator.pop di ChatForwardSheet tidak dipanggil di dalam _toggleRoom.
      final sheet =
          File('lib/features/chat/widgets/chat_forward_sheet.dart')
              .readAsStringSync();
      final toggleMatch =
          RegExp(r'void _toggleRoom\([\s\S]*?\n  \}').firstMatch(sheet);
      expect(toggleMatch, isNotNull);
      expect(toggleMatch!.group(0), isNot(contains('Navigator')));
    });
  });
}
