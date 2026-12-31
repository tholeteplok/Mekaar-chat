import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mekaar_chat/core/providers/time_tick_provider.dart';
import 'package:mekaar_chat/core/widgets/avatar.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/models/user_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/call_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/repositories/forwarding_protection_repository.dart';
import 'package:mekaar_chat/data/repositories/screen_protection_repository.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/providers/forwarding_protection_provider.dart';
import 'package:mekaar_chat/features/chat/providers/screen_protection_provider.dart';
import 'package:mekaar_chat/features/chat/screens/chat_screen.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_app_bar.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';

class _FakeAuthRepository extends Fake implements AuthRepository {}

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier() : super(_FakeAuthRepository()) {
    state = AuthState(
      profile: Profile(
        id: 'viewer_me',
        username: 'penonton_utama',
        fullName: 'Penonton Utama',
        displayName: 'Penonton Utama',
        avatarUrl: 'https://cdn.example.test/viewer-photo.jpg',
        email: 'viewer@example.test',
        pinHash: 'hash',
        createdAt: DateTime.utc(2026, 1, 1),
        updatedAt: DateTime.utc(2026, 1, 1),
      ),
      isPinSet: true,
      unlockMode: AuthUnlockMode.master,
    );
  }
}

class _FakeChatRoomsNotifier
    extends StateNotifier<AsyncValue<List<Map<String, dynamic>>>>
    implements ChatRoomsNotifier {
  _FakeChatRoomsNotifier(List<Map<String, dynamic>> rooms)
      : super(AsyncValue.data(rooms));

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
  Future<void> endLiveLocationMessage({
    required String messageId,
    required double latitude,
    required double longitude,
  }) async {}

  @override
  bool canEdit(Message message, {required bool isGuardianRoom}) => true;

  @override
  bool canForward(Message message, {bool forwardingProtectionActive = false}) =>
      true;
}

class _FakeCallRepository extends Fake implements CallRepository {
  @override
  Future<void> hideCalls(Set<String> callIds, {String? roomId}) async {}
}

class _FakeChatRepository extends Fake implements ChatRepository {
  Future<Map<String, dynamic>?> Function(String profileId)? onSearchProfile;

  @override
  Future<Map<String, dynamic>?> searchProfileById(String profileId) async {
    final handler = onSearchProfile;
    if (handler != null) {
      return handler(profileId);
    }
    return null;
  }

  @override
  Future<int> getRoomEncryptionVersion(String roomId) async => 0;

  @override
  Future<List<Map<String, dynamic>>> getRooms({
    void Function(List<Map<String, dynamic>>)? onInitialInboxReady,
  }) async =>
      [];

  @override
  Future<List<Map<String, dynamic>>> getCachedRooms() async => [];

  @override
  Future<int> getRoomDisappearingHours(String roomId) async => 0;

  @override
  Future<int> getRoomDisappearingMinutes(String roomId) async => 0;

  @override
  Future<void> updateRoomDisappearingDuration(String roomId, int minutes) async {}

  @override
  Future<bool> getRoomBurnOnExit(String roomId) async => false;

  @override
  Future<Map<String, dynamic>?> getRoomScheduledWipe(String roomId) async =>
      null;

  @override
  Future<void> updateLastSeen() async {}

  @override
  Future<DateTime?> getLastSeen(String userId) async => null;

  @override
  Future<DateTime?> getOtherParticipantLastRead(String roomId) async => null;

  @override
  Future<DateTime?> getMyLastRead(String roomId) async => null;

  @override
  Future<Message?> ensureMessageLoaded(String roomId, String messageId) async =>
      null;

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
  }) =>
      true;

  @override
  bool canEditMessage(
    Message message, {
    required bool isGuardianRoom,
    DateTime? now,
  }) =>
      true;

  @override
  String? getEditRestrictionReason(
    Message message, {
    required bool isGuardianRoom,
    DateTime? now,
  }) =>
      null;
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
    state = isGroup
        ? (encryptionVersion >= 1
            ? E2eeRoomStatus.groupE2eeReady
            : E2eeRoomStatus.groupServerEncrypted)
        : E2eeRoomStatus.ready;
  }
}

String _extractFunctionBlock(String sql, String signature) {
  final start = sql.indexOf(signature);
  expect(start, greaterThanOrEqualTo(0), reason: 'Tidak menemukan $signature');
  final end = sql.indexOf(r'$$;', start);
  expect(end, greaterThan(start), reason: 'Tidak menemukan penutup fungsi \$\$;');
  return sql.substring(start, end + 3);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Kontrak Migrasi 201 & Probe 201', () {
    final mig199File = File(
      'supabase/migrations/199_wave1_calls_devices_v2_rpcs_edge_rl_and_perf.sql',
    );
    final mig201File = File(
      'supabase/migrations/201_fix_inbox_counterpart_avatar_fallback.sql',
    );
    final probe201File = File('supabase/probes/probe_201_inbox_avatar.sql');

    test('migrasi 201 ada, membedakan dc.other_user_id IS NULL, tanpa fallback penonton ke lawan, dan grant tepat', () {
      expect(mig201File.existsSync(), isTrue);
      final sql201 = mig201File.readAsStringSync();

      // Nol kemunculan COALESCE(dc.avatar_url, me.avatar_url) di seluruh berkas 201
      expect(sql201, isNot(contains('COALESCE(dc.avatar_url, me.avatar_url)')));

      // Tepat 3 cabang WHEN dc.other_user_id IS NULL (name, avatar, avatarUrl)
      expect(
        RegExp(r'WHEN\s+dc\.other_user_id\s+IS\s+NULL\s+THEN').allMatches(sql201).length,
        equals(3),
      );

      // Tidak ada referensi get_user_inbox berargumen (termasuk di komentar)
      expect(
        RegExp(r'get_user_inbox\s*\(([^)]+)\)', caseSensitive: false).hasMatch(sql201),
        isFalse,
      );

      // Grant & revoke persis, service_role tidak dicabut
      expect(
        sql201,
        contains('REVOKE ALL ON FUNCTION public.get_user_inbox() FROM PUBLIC, anon;'),
      );
      expect(
        sql201,
        contains('GRANT EXECUTE ON FUNCTION public.get_user_inbox() TO authenticated;'),
      );
      expect(
        RegExp(
          r'REVOKE\s+ALL\s+ON\s+FUNCTION\s+public\.get_user_inbox\(\)\s+FROM\s+[^;]*service_role',
          caseSensitive: false,
        ).hasMatch(sql201),
        isFalse,
      );
    });

    test('diff fungsi get_user_inbox() 201 vs 199 hanya 3 ekspresi identitas non-grup', () {
      final fn199 = _extractFunctionBlock(
        mig199File.readAsStringSync(),
        'CREATE OR REPLACE FUNCTION public.get_user_inbox()',
      );
      final fn201 = _extractFunctionBlock(
        mig201File.readAsStringSync(),
        'CREATE OR REPLACE FUNCTION public.get_user_inbox()',
      );

      final oldNameBlock = '''                'name', CASE
                    WHEN mr.room_type = 'group' THEN
                        COALESCE(NULLIF(mr.group_name, ''), 'Grup Mekaar')
                    ELSE
                        COALESCE(NULLIF(dc.display_name, ''), NULLIF(dc.full_name, ''), NULLIF(dc.username, ''), NULLIF(me.display_name, ''), NULLIF(me.full_name, ''), NULLIF(me.username, ''), 'User')
                END,''';
      final newNameBlock = '''                'name', CASE
                    WHEN mr.room_type = 'group' THEN
                        COALESCE(NULLIF(mr.group_name, ''), 'Grup Mekaar')
                    WHEN dc.other_user_id IS NULL THEN
                        COALESCE(NULLIF(me.display_name, ''), NULLIF(me.full_name, ''), NULLIF(me.username, ''), 'User')
                    ELSE
                        COALESCE(NULLIF(dc.display_name, ''), NULLIF(dc.full_name, ''), NULLIF(dc.username, ''), 'User')
                END,''';

      final oldAvatarBlock = '''                'avatar', CASE
                    WHEN mr.room_type = 'group' THEN
                        UPPER(SUBSTRING(COALESCE(NULLIF(mr.group_name, ''), 'G'), 1, 1))
                    ELSE
                        UPPER(SUBSTRING(COALESCE(NULLIF(dc.display_name, ''), NULLIF(dc.full_name, ''), NULLIF(dc.username, ''), NULLIF(me.display_name, ''), NULLIF(me.full_name, ''), NULLIF(me.username, ''), 'U'), 1, 1))
                END,''';
      final newAvatarBlock = '''                'avatar', CASE
                    WHEN mr.room_type = 'group' THEN
                        UPPER(SUBSTRING(COALESCE(NULLIF(mr.group_name, ''), 'G'), 1, 1))
                    WHEN dc.other_user_id IS NULL THEN
                        UPPER(SUBSTRING(COALESCE(NULLIF(me.display_name, ''), NULLIF(me.full_name, ''), NULLIF(me.username, ''), 'U'), 1, 1))
                    ELSE
                        UPPER(SUBSTRING(COALESCE(NULLIF(dc.display_name, ''), NULLIF(dc.full_name, ''), NULLIF(dc.username, ''), 'U'), 1, 1))
                END,''';

      final oldAvatarUrlBlock = '''                'avatarUrl', CASE
                    WHEN mr.room_type = 'group' THEN mr.group_avatar_url
                    ELSE COALESCE(dc.avatar_url, me.avatar_url)
                END,''';
      final newAvatarUrlBlock = '''                'avatarUrl', CASE
                    WHEN mr.room_type = 'group' THEN mr.group_avatar_url
                    WHEN dc.other_user_id IS NULL THEN me.avatar_url
                    ELSE dc.avatar_url
                END,''';

      expect(fn199, contains(oldNameBlock));
      expect(fn199, contains(oldAvatarBlock));
      expect(fn199, contains(oldAvatarUrlBlock));

      final expectedFn201 = fn199
          .replaceFirst(oldNameBlock, newNameBlock)
          .replaceFirst(oldAvatarBlock, newAvatarBlock)
          .replaceFirst(oldAvatarUrlBlock, newAvatarUrlBlock);

      expect(fn201, equals(expectedFn201));
    });

    test('probe 201 rollback-safe dan memuat 6 skenario wajib', () {
      expect(probe201File.existsSync(), isTrue);
      final probe = probe201File.readAsStringSync();

      expect(probe, contains('BEGIN;'));
      expect(probe, contains('ROLLBACK;'));
      expect(probe, contains('PASS'));
      expect(probe, contains('FAIL'));
      expect(probe, contains('01..201'));
      expect(probe, contains('199/200'));
      expect(probe, contains("set_config(\n    'request.jwt.claims'"));
      expect(probe, contains('public.get_user_inbox()'));

      for (final scenario in const [
        '01_lawan_tanpa_foto_avatar_null_bukan_foto_penonton',
        '02_lawan_berfoto_tampil_foto_lawan',
        '03_room_mandiri_tanpa_lawan_foto_dan_nama_penonton',
        '04_grup_tanpa_foto_avatar_null',
        '05_lawan_semua_nama_kosong_fallback_user_u',
        '06_grants_anon_public_ditolak_authenticated_diizinkan',
      ]) {
        expect(probe, contains(scenario), reason: 'Skenario $scenario wajib ada');
      }
    });
  });

  group('Struktural & Perilaku Klien ChatScreen (Avatar 1:1)', () {
    test('struktural: _effectiveAvatarUrl hanya fallback widget.chatAvatarUrl sebelum _avatarUrlResolved', () {
      final src = File('lib/features/chat/screens/chat_screen.dart').readAsStringSync();
      final m = RegExp(
        r'String\?\s+get\s+_effectiveAvatarUrl\s*=>[\s\S]*?;',
      ).firstMatch(src);
      expect(m, isNotNull);
      final getter = m!.group(0)!;
      expect(getter, contains('_avatarUrlResolved'));
      expect(getter, contains('? _resolvedAvatarUrl'));
      expect(getter, contains(': (_resolvedAvatarUrl ?? widget.chatAvatarUrl)'));
    });

    Widget buildHarness({
      required String roomId,
      required _FakeChatRepository chatRepo,
      List<Map<String, dynamic>> cachedRooms = const [],
      String chatName = 'Budi',
      String chatAvatar = 'B',
      String? chatAvatarUrl = 'https://cdn.example.test/viewer-photo.jpg',
      String? otherUserId = 'peer_no_photo',
    }) {
      return ProviderScope(
        key: UniqueKey(),
        overrides: [
          authProvider.overrideWith((ref) => _FakeAuthNotifier()),
          chatActionsProvider.overrideWithValue(_FakeChatActionsNotifier()),
          chatRoomsProvider.overrideWith((ref) => _FakeChatRoomsNotifier(cachedRooms)),
          callRepositoryProvider.overrideWithValue(_FakeCallRepository()),
          chatRepositoryProvider.overrideWithValue(chatRepo),
          chatMessagesProvider(roomId).overrideWith(
            (ref) => Stream.value(const <Message>[]),
          ),
          roomScreenProtectionProvider(roomId).overrideWith(
            (ref) => Stream.value(const RoomScreenProtection.failClosed()),
          ),
          roomForwardingProtectionProvider(roomId).overrideWith(
            (ref) => Stream.value(const RoomForwardingProtection.failClosed()),
          ),
          chatThemeProvider.overrideWith((ref) => _FakeChatThemeNotifier()),
          e2eeRoomStatusProvider(roomId).overrideWith(
            (ref) => _FakeE2eeRoomStatusNotifier(roomId),
          ),
          timeTickProvider.overrideWith((ref) => Stream.value(DateTime.utc(2026, 12, 31))),
        ],
        child: MaterialApp(
          home: ChatScreen(
            chatId: roomId,
            chatName: chatName,
            chatAvatar: chatAvatar,
            chatAvatarUrl: chatAvatarUrl,
            otherUserId: otherUserId,
            isGroup: false,
          ),
        ),
      );
    }

    testWidgets(
      'avatar_kontak_tanpa_foto_tidak_mewarisi_foto_penonton',
      (tester) async {
        // Varian A: cache miss dengan widget.chatAvatarUrl berisi foto penonton
        const missRoomId = 'room_miss_no_photo';
        final missRepo = _FakeChatRepository()
          ..onSearchProfile = (id) async => {
                'id': id,
                'display_name': 'Budi',
                'full_name': 'Budi Santoso',
                'username': 'budisantoso',
                'avatar_url': null,
              };

        await tester.pumpWidget(
          buildHarness(
            roomId: missRoomId,
            chatRepo: missRepo,
            cachedRooms: const [],
            chatAvatarUrl: 'https://cdn.example.test/viewer-photo.jpg',
            otherUserId: 'peer_no_photo',
          ),
        );
        await tester.pumpAndSettle();

        final missAppBar = tester.widget<ChatAppBar>(find.byType(ChatAppBar));
        expect(missAppBar.avatarUrl, isNull);
        final missAvatar = tester.widget<Avatar>(
          find.descendant(
            of: find.byType(ChatAppBar),
            matching: find.byType(Avatar),
          ),
        );
        expect(missAvatar.imageUrl, isNull);
        expect(
          find.descendant(
            of: find.byType(ChatAppBar),
            matching: find.byType(Image),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(ChatAppBar),
            matching: find.text('B'),
          ),
          findsOneWidget,
        );

        // Varian B: cache hit beracun (cache menyimpan foto penonton), lalu
        // revalidasi latar mengembalikan avatar_url: null -> beralih ke inisial
        const hitRoomId = 'room_hit_poisoned';
        final completer = Completer<Map<String, dynamic>?>();
        final hitRepo = _FakeChatRepository()
          ..onSearchProfile = (_) => completer.future;

        await tester.pumpWidget(
          buildHarness(
            roomId: hitRoomId,
            chatRepo: hitRepo,
            cachedRooms: const [
              {
                'id': hitRoomId,
                'isGroup': false,
                'otherUserId': 'peer_no_photo',
                'name': 'Budi',
                'avatar': 'B',
                'avatarUrl': 'https://cdn.example.test/viewer-photo.jpg',
              },
            ],
            chatAvatarUrl: 'https://cdn.example.test/viewer-photo.jpg',
            otherUserId: 'peer_no_photo',
          ),
        );
        await tester.pump();

        // Sebelum revalidasi selesai, cache masih tampil
        final beforeBar = tester.widget<ChatAppBar>(find.byType(ChatAppBar));
        expect(beforeBar.avatarUrl, equals('https://cdn.example.test/viewer-photo.jpg'));

        // Revalidasi latar mengembalikan profil peer dengan avatar_url: null
        completer.complete({
          'id': 'peer_no_photo',
          'display_name': 'Budi',
          'full_name': 'Budi Santoso',
          'username': 'budisantoso',
          'avatar_url': null,
        });
        await tester.pumpAndSettle();

        final afterBar = tester.widget<ChatAppBar>(find.byType(ChatAppBar));
        expect(afterBar.avatarUrl, isNull);
        expect(
          find.descendant(
            of: find.byType(ChatAppBar),
            matching: find.byType(Image),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(ChatAppBar),
            matching: find.text('B'),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'interleaving: revalidasi latar selesai sesudah dispose tidak melempar setState',
      (tester) async {
        const roomId = 'room_dispose_race';
        final completer = Completer<Map<String, dynamic>?>();
        final repo = _FakeChatRepository()
          ..onSearchProfile = (_) => completer.future;

        await tester.pumpWidget(
          buildHarness(
            roomId: roomId,
            chatRepo: repo,
            cachedRooms: const [
              {
                'id': roomId,
                'isGroup': false,
                'otherUserId': 'peer_race',
                'name': 'Rani',
                'avatar': 'R',
                'avatarUrl': 'https://cdn.example.test/old-rani.jpg',
              },
            ],
            chatName: 'Rani',
            chatAvatar: 'R',
            chatAvatarUrl: 'https://cdn.example.test/old-rani.jpg',
            otherUserId: 'peer_race',
          ),
        );
        await tester.pump();

        // Tutup layar sebelum revalidasi selesai
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        completer.complete({
          'id': 'peer_race',
          'display_name': 'Rani Baru',
          'avatar_url': null,
        });
        await tester.pump();

        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'interleaving: revalidasi gagal jaringan mempertahankan avatar cache',
      (tester) async {
        const roomId = 'room_net_fail';
        final repo = _FakeChatRepository()
          ..onSearchProfile = (_) async {
            throw const SocketException('offline');
          };

        await tester.pumpWidget(
          buildHarness(
            roomId: roomId,
            chatRepo: repo,
            cachedRooms: const [
              {
                'id': roomId,
                'isGroup': false,
                'otherUserId': 'peer_cached',
                'name': 'Dina',
                'avatar': 'D',
                'avatarUrl': 'https://cdn.example.test/cached-peer.jpg',
              },
            ],
            chatName: 'Dina',
            chatAvatar: 'D',
            chatAvatarUrl: 'https://cdn.example.test/cached-peer.jpg',
            otherUserId: 'peer_cached',
          ),
        );
        await tester.pumpAndSettle();

        final appBar = tester.widget<ChatAppBar>(find.byType(ChatAppBar));
        expect(appBar.avatarUrl, equals('https://cdn.example.test/cached-peer.jpg'));
      },
    );

    testWidgets(
      'interleaving: peer ganti foto di tengah sesi lalu ruang dibuka ulang menampilkan foto baru',
      (tester) async {
        const roomId = 'room_photo_changed';
        String? serverAvatar = 'https://cdn.example.test/old.jpg';
        final repo = _FakeChatRepository()
          ..onSearchProfile = (id) async => {
                'id': id,
                'display_name': 'Eka',
                'avatar_url': serverAvatar,
              };

        final staleCache = [
          {
            'id': roomId,
            'isGroup': false,
            'otherUserId': 'peer_eka',
            'name': 'Eka',
            'avatar': 'E',
            'avatarUrl': 'https://cdn.example.test/old.jpg',
          },
        ];

        // Pembukaan pertama: foto lama
        await tester.pumpWidget(
          buildHarness(
            roomId: roomId,
            chatRepo: repo,
            cachedRooms: staleCache,
            chatName: 'Eka',
            chatAvatar: 'E',
            chatAvatarUrl: 'https://cdn.example.test/old.jpg',
            otherUserId: 'peer_eka',
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.widget<ChatAppBar>(find.byType(ChatAppBar)).avatarUrl,
          equals('https://cdn.example.test/old.jpg'),
        );

        // Tutup ruang & peer mengganti foto di server sementara cache masih usang
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        serverAvatar = 'https://cdn.example.test/new.jpg';

        // Buka ulang ruang -> foto baru tampil
        await tester.pumpWidget(
          buildHarness(
            roomId: roomId,
            chatRepo: repo,
            cachedRooms: staleCache,
            chatName: 'Eka',
            chatAvatar: 'E',
            chatAvatarUrl: 'https://cdn.example.test/old.jpg',
            otherUserId: 'peer_eka',
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.widget<ChatAppBar>(find.byType(ChatAppBar)).avatarUrl,
          equals('https://cdn.example.test/new.jpg'),
        );
      },
    );
  });
}
