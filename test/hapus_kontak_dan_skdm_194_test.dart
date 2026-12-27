import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:mekaar_chat/core/widgets/mekaar_dialog.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/nearby_friends_provider.dart';
import 'package:mekaar_chat/features/chat/screens/contact_list_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthState;

class _FakeAuthRepo extends Fake implements AuthRepository {}

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier(AuthState initial) : super(_FakeAuthRepo()) {
    state = initial;
  }
}

class _FakePrivateContactRepo extends PrivateContactRepository {
  @override
  Future<Set<String>> getHiddenContactUserIds() async => {};

  @override
  Future<Map<String, int>> getContactVaultSlots() async => {};

  @override
  Future<bool> isVaultedHarvested(String userId) async => true;

  @override
  Future<void> removeHiddenContact(String contactUserId) async {}
}

class _FakeSupabaseService extends SupabaseService {
  final String? _uid;
  final SupabaseClient? _fakeClient;

  _FakeSupabaseService({String? uid = 'user-me', SupabaseClient? client})
      : _uid = uid,
        _fakeClient = client;

  @override
  String? get currentUserId => _uid;

  @override
  SupabaseClient get client => _fakeClient ?? (throw StateError('No fake client'));
}

class _FakeContactRepo extends Fake implements ContactRepository {
  @override
  PrivateContactRepository get privateContactRepo => _FakePrivateContactRepo();

  @override
  String? get currentUserId => 'user-me';

  @override
  Future<List<ContactItem>> getContacts() async => const [];
}

class _FakeNearbyFriendsNotifier extends StateNotifier<NearbyFriendsState>
    implements NearbyFriendsNotifier {
  _FakeNearbyFriendsNotifier() : super(const NearbyFriendsState());

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PartialFailContactsNotifier
    extends StateNotifier<AsyncValue<List<ContactItem>>>
    implements ContactsNotifier {
  final List<(String id, ContactHistoryDeleteMode mode)> calls = [];
  final Set<String> legalHoldIds;
  final Map<String, List<String>> preservedLegalHoldRoomsByContact;
  final Map<String, List<String>> preservedGuardianRoomsByContact;

  _PartialFailContactsNotifier(
    List<ContactItem> initial, {
    this.legalHoldIds = const {},
    this.preservedLegalHoldRoomsByContact = const {},
    this.preservedGuardianRoomsByContact = const {},
  }) : super(AsyncValue.data(initial));

  @override
  Future<void> refreshContacts({bool forceLoading = false}) async {}

  @override
  Future<DeleteContactResult> deleteContact(
    String contactUserId, {
    ContactHistoryDeleteMode historyMode = ContactHistoryDeleteMode.selfOnly,
  }) async {
    calls.add((contactUserId, historyMode));
    if (legalHoldIds.contains(contactUserId)) {
      throw Exception('LEGAL_HOLD_BLOCKED: penahanan bukti hukum aktif');
    }
    state.whenData((list) {
      state = AsyncValue.data(
        list.where((c) => c.contactUserId != contactUserId).toList(),
      );
    });
    return DeleteContactResult(
      deleted: true,
      historyMode: historyMode,
      preservedLegalHoldRoomIds:
          preservedLegalHoldRoomsByContact[contactUserId] ?? const [],
      preservedGuardianRoomIds:
          preservedGuardianRoomsByContact[contactUserId] ?? const [],
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ThrowingGetRoomsChatRepo extends ChatRepository {
  _ThrowingGetRoomsChatRepo(super.supabaseService);

  @override
  Future<List<Map<String, dynamic>>> getRooms({
    void Function(List<Map<String, dynamic>> fastRooms)? onInitialInboxReady,
  }) async {
    throw StateError('Jaringan putus saat memuat inbox');
  }
}

Map<String, dynamic> _roomMap({
  required String id,
  required String name,
  String roomType = 'normal',
  bool isGroup = false,
  bool isGuardian = false,
  String otherUserId = 'peer-1',
  String timestamp = '2026-12-26T01:00:00Z',
}) {
  return {
    'id': id,
    'room_id': id,
    'roomType': roomType,
    'room_type': roomType,
    'name': name,
    'chat_name': name,
    'otherUserId': otherUserId,
    'other_user_id': otherUserId,
    'isGroup': isGroup,
    'is_group': isGroup,
    'isGuardian': isGuardian,
    'is_guardian': isGuardian,
    'isArchived': false,
    'is_archived': false,
    'timestamp': timestamp,
  };
}

Future<void> _seedMessage(
  Database db, {
  required String id,
  required String roomId,
  String senderId = 'peer-1',
  String content = 'halo',
  String createdAt = '2026-12-26T01:00:00Z',
}) async {
  await db.insert('local_messages', {
    'id': id,
    'room_id': roomId,
    'sender_id': senderId,
    'content': content,
    'msg_type': 'text',
    'created_at': createdAt,
    'updated_at': createdAt,
  });
}

Future<void> _seedCall(
  Database db, {
  required String id,
  required String roomId,
  String createdAt = '2026-12-26T01:00:00Z',
}) async {
  await db.insert('local_calls', {
    'id': id,
    'room_id': roomId,
    'caller_id': 'user-me',
    'receiver_id': 'peer-1',
    'call_type': 'voice',
    'status': 'ended',
    'created_at': createdAt,
    'updated_at': createdAt,
  });
}

Future<int> _countRows(Database db, String table, String roomId) async {
  final rows = await db.query(table, where: 'room_id = ?', whereArgs: [roomId]);
  return rows.length;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database db;
  late ChatRepository chatRepo;
  late _FakeSupabaseService fakeSupabase;

  setUpAll(() async {
    sqfliteFfiInit();
    await initializeDateFormatting('id_ID', null);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 1,
        singleInstance: false,
        onCreate: (database, _) async {
          await database.execute('''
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
          await database.execute('''
            CREATE TABLE local_rooms_cache (
              room_id TEXT PRIMARY KEY,
              room_type TEXT NOT NULL,
              chat_name TEXT NOT NULL,
              avatar_url TEXT,
              other_user_id TEXT,
              is_guardian INTEGER NOT NULL DEFAULT 0,
              is_muted INTEGER NOT NULL DEFAULT 0,
              is_archived INTEGER NOT NULL DEFAULT 0,
              unread_count INTEGER NOT NULL DEFAULT 0,
              is_group INTEGER NOT NULL DEFAULT 0,
              member_count INTEGER NOT NULL DEFAULT 0,
              scheduled_wipe_mode TEXT DEFAULT 'off',
              scheduled_wipe_time TEXT,
              scheduled_wipe_target_at TEXT,
              local_last_read_at TEXT,
              raw_json TEXT NOT NULL,
              updated_at TEXT NOT NULL
            )
          ''');
          await database.execute('''
            CREATE TABLE local_calls (
              id TEXT PRIMARY KEY,
              room_id TEXT NOT NULL,
              caller_id TEXT NOT NULL,
              receiver_id TEXT NOT NULL,
              call_type TEXT NOT NULL,
              status TEXT NOT NULL,
              started_at TEXT,
              ended_at TEXT,
              duration_seconds INTEGER NOT NULL DEFAULT 0,
              created_at TEXT NOT NULL,
              updated_at TEXT NOT NULL
            )
          ''');
        },
      ),
    );
    LocalMessageDatabase.instance.setDatabaseForTest(db, ftsAvailable: false);
    fakeSupabase = _FakeSupabaseService();
    chatRepo = ChatRepository(fakeSupabase);
  });

  tearDown(() async {
    chatRepo.clearSessionCaches();
    LocalMessageDatabase.instance.setDatabaseForTest(null);
    await db.close();
  });

  group('Matriks regresi hapus kontak Opsi 2 (migrasi 194)', () {
    test('hapus_kontak_hanya_grup_bersama_cache_grup_utuh', () async {
      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(
          id: 'grp-shared',
          name: 'Grup Tim',
          roomType: 'group',
          isGroup: true,
        ),
      ]);
      await _seedMessage(db, id: 'm-grp', roomId: 'grp-shared', content: 'tetap');

      final cleaned = <String>[];
      final repo = ContactRepository(
        fakeSupabase,
        privateContactRepo: _FakePrivateContactRepo(),
        chatRepository: chatRepo,
        deleteContactRpcOverride: (_, mode) async => {
          'deleted': true,
          'history_mode': mode.rpcValue,
          'deleted_room_ids': <String>[],
          'cleared_room_ids': <String>[],
          'preserved_guardian_room_ids': <String>[],
        },
        purgeRoomLocalOverride: (roomId) async => cleaned.add(roomId),
      );

      final result = await repo.deleteContact(
        'peer-1',
        historyMode: ContactHistoryDeleteMode.bothSides,
      );

      expect(result.deleted, isTrue);
      expect(cleaned, isEmpty);
      expect(await _countRows(db, 'local_rooms_cache', 'grp-shared'), 1);
      expect(await _countRows(db, 'local_messages', 'grp-shared'), 1);
    });

    test('hapus_kontak_direct_dan_grup_cache_direct_bersih_grup_utuh', () async {
      SharedPreferences.setMockInitialValues({
        'hidden_call_ids_dm-1': ['c-dm-1'],
        'hidden_call_ids_grp-1': ['c-grp-1'],
      });
      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(id: 'dm-1', name: 'Budi', roomType: 'normal'),
        _roomMap(id: 'grp-1', name: 'Grup Keluarga', roomType: 'group', isGroup: true),
      ]);
      await _seedMessage(db, id: 'm-dm-1', roomId: 'dm-1');
      await _seedMessage(db, id: 'm-grp-1', roomId: 'grp-1');
      await _seedCall(db, id: 'c-dm-1', roomId: 'dm-1');
      await _seedCall(db, id: 'c-grp-1', roomId: 'grp-1');

      final repo = ContactRepository(
        fakeSupabase,
        privateContactRepo: _FakePrivateContactRepo(),
        chatRepository: chatRepo,
        deleteContactRpcOverride: (_, mode) async => {
          'deleted': true,
          'history_mode': mode.rpcValue,
          'deleted_room_ids': ['dm-1'],
          'cleared_room_ids': <String>[],
          'preserved_guardian_room_ids': <String>[],
        },
      );

      final result = await repo.deleteContact(
        'peer-1',
        historyMode: ContactHistoryDeleteMode.bothSides,
      );

      expect(result.deletedRoomIds, ['dm-1']);
      expect(await _countRows(db, 'local_rooms_cache', 'dm-1'), 0);
      expect(await _countRows(db, 'local_messages', 'dm-1'), 0);
      expect(await _countRows(db, 'local_calls', 'dm-1'), 0);
      expect(await _countRows(db, 'local_rooms_cache', 'grp-1'), 1);
      expect(await _countRows(db, 'local_messages', 'grp-1'), 1);
      expect(await _countRows(db, 'local_calls', 'grp-1'), 1);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('hidden_call_ids_dm-1'), isNull);
      expect(prefs.getStringList('hidden_call_ids_grp-1'), ['c-grp-1']);
    });

    test('hapus_kontak_legal_hold_kontak_terhapus_room_tidak_dibersihkan_lokal', () async {
      SharedPreferences.setMockInitialValues({
        'hidden_call_ids_dm-hold': ['c-hold'],
        'hidden_call_ids_dm-hold-guard': ['c-hold-guard'],
      });
      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(id: 'dm-hold', name: 'Ani Hold', roomType: 'normal'),
        _roomMap(
          id: 'dm-hold-guard',
          name: 'Ani Hold',
          roomType: 'guardian',
          isGuardian: true,
        ),
        _roomMap(id: 'grp-hold', name: 'Grup Hold', roomType: 'group', isGroup: true),
      ]);
      await _seedMessage(db, id: 'm-hold', roomId: 'dm-hold');
      await _seedMessage(db, id: 'm-hold-guard', roomId: 'dm-hold-guard');
      await _seedMessage(db, id: 'm-grp-hold', roomId: 'grp-hold');
      await _seedCall(db, id: 'c-hold', roomId: 'dm-hold');
      await _seedCall(db, id: 'c-hold-guard', roomId: 'dm-hold-guard');

      final cleaned = <String>[];
      ContactHistoryDeleteMode? sentMode;
      final repo = ContactRepository(
        fakeSupabase,
        privateContactRepo: _FakePrivateContactRepo(),
        chatRepository: chatRepo,
        deleteContactRpcOverride: (_, mode) async {
          sentMode = mode;
          return {
            'deleted': true,
            'history_mode': mode.rpcValue,
            'deleted_room_ids': <String>[],
            'cleared_room_ids': <String>[],
            'preserved_guardian_room_ids': ['dm-hold-guard'],
            'preserved_legal_hold_room_ids': ['dm-hold'],
          };
        },
        purgeRoomLocalOverride: (roomId) async => cleaned.add(roomId),
      );

      final resultSelf = await repo.deleteContact(
        'peer-hold',
        historyMode: ContactHistoryDeleteMode.selfOnly,
      );
      expect(sentMode, ContactHistoryDeleteMode.selfOnly);
      expect(resultSelf.deleted, isTrue);
      expect(resultSelf.preservedLegalHoldRoomIds, ['dm-hold']);
      expect(resultSelf.preservedGuardianRoomIds, ['dm-hold-guard']);
      expect(resultSelf.localCleanupRoomIds, isEmpty);

      final resultBoth = await repo.deleteContact(
        'peer-hold',
        historyMode: ContactHistoryDeleteMode.bothSides,
      );
      expect(sentMode, ContactHistoryDeleteMode.bothSides);
      expect(resultBoth.deleted, isTrue);
      expect(resultBoth.preservedLegalHoldRoomIds, ['dm-hold']);
      expect(resultBoth.preservedGuardianRoomIds, ['dm-hold-guard']);
      expect(resultBoth.localCleanupRoomIds, isEmpty);

      expect(cleaned, isEmpty);
      expect(await _countRows(db, 'local_rooms_cache', 'dm-hold'), 1);
      expect(await _countRows(db, 'local_messages', 'dm-hold'), 1);
      expect(await _countRows(db, 'local_calls', 'dm-hold'), 1);
      expect(await _countRows(db, 'local_rooms_cache', 'dm-hold-guard'), 1);
      expect(await _countRows(db, 'local_messages', 'dm-hold-guard'), 1);
      expect(await _countRows(db, 'local_calls', 'dm-hold-guard'), 1);
      expect(await _countRows(db, 'local_rooms_cache', 'grp-hold'), 1);
      expect(await _countRows(db, 'local_messages', 'grp-hold'), 1);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('hidden_call_ids_dm-hold'), ['c-hold']);
      expect(prefs.getStringList('hidden_call_ids_dm-hold-guard'), ['c-hold-guard']);

      // Toleransi respons server lama tanpa field preserved_legal_hold_room_ids.
      final legacyParsed = DeleteContactResult.fromRpcResponse(
        {
          'deleted': true,
          'history_mode': 'self_only',
          'deleted_room_ids': <String>[],
          'cleared_room_ids': <String>[],
          'preserved_guardian_room_ids': <String>[],
        },
        fallbackMode: ContactHistoryDeleteMode.selfOnly,
      );
      expect(legacyParsed.preservedLegalHoldRoomIds, isEmpty);
    });

    test('hapus_kontak_guardian_aktif_dikecualikan_dan_grup_utuh', () async {
      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(id: 'dm-normal', name: 'Wali', roomType: 'normal'),
        _roomMap(
          id: 'dm-guardian-active',
          name: 'Wali',
          roomType: 'guardian',
          isGuardian: true,
        ),
        _roomMap(id: 'grp-safe', name: 'Grup Aman', roomType: 'group', isGroup: true),
      ]);
      await _seedMessage(db, id: 'm-normal', roomId: 'dm-normal');
      await _seedMessage(db, id: 'm-guard', roomId: 'dm-guardian-active');
      await _seedMessage(db, id: 'm-grp', roomId: 'grp-safe');

      final repo = ContactRepository(
        fakeSupabase,
        privateContactRepo: _FakePrivateContactRepo(),
        chatRepository: chatRepo,
        deleteContactRpcOverride: (_, mode) async => {
          'deleted': true,
          'history_mode': mode.rpcValue,
          'deleted_room_ids': ['dm-normal'],
          'cleared_room_ids': <String>[],
          'preserved_guardian_room_ids': ['dm-guardian-active'],
        },
      );

      final result = await repo.deleteContact(
        'peer-guardian',
        historyMode: ContactHistoryDeleteMode.bothSides,
      );

      expect(result.preservedGuardianRoomIds, ['dm-guardian-active']);
      expect(result.localCleanupRoomIds, ['dm-normal']);
      expect(await _countRows(db, 'local_rooms_cache', 'dm-normal'), 0);
      expect(await _countRows(db, 'local_messages', 'dm-normal'), 0);
      expect(await _countRows(db, 'local_rooms_cache', 'dm-guardian-active'), 1);
      expect(await _countRows(db, 'local_messages', 'dm-guardian-active'), 1);
      expect(await _countRows(db, 'local_rooms_cache', 'grp-safe'), 1);
      expect(await _countRows(db, 'local_messages', 'grp-safe'), 1);
    });

    test('hapus_kontak_guardian_dan_grup', () async {
      // Guardian nonaktif ikut dibersihkan saat mode self_only/both_sides; grup tetap utuh.
      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(
          id: 'dm-guardian-expired',
          name: 'Eks Wali',
          roomType: 'guardian',
          isGuardian: true,
        ),
        _roomMap(id: 'grp-1', name: 'Grup 1', roomType: 'group', isGroup: true),
      ]);
      await _seedMessage(db, id: 'm-ge', roomId: 'dm-guardian-expired');
      await _seedMessage(db, id: 'm-g1', roomId: 'grp-1');

      final repo = ContactRepository(
        fakeSupabase,
        privateContactRepo: _FakePrivateContactRepo(),
        chatRepository: chatRepo,
        deleteContactRpcOverride: (_, mode) async => {
          'deleted': true,
          'history_mode': mode.rpcValue,
          'deleted_room_ids': <String>[],
          'cleared_room_ids': ['dm-guardian-expired'],
          'preserved_guardian_room_ids': <String>[],
        },
      );

      final result = await repo.deleteContact(
        'peer-exp',
        historyMode: ContactHistoryDeleteMode.selfOnly,
      );

      expect(result.clearedRoomIds, ['dm-guardian-expired']);
      expect(await _countRows(db, 'local_rooms_cache', 'dm-guardian-expired'), 0);
      expect(await _countRows(db, 'local_messages', 'dm-guardian-expired'), 0);
      expect(await _countRows(db, 'local_rooms_cache', 'grp-1'), 1);
      expect(await _countRows(db, 'local_messages', 'grp-1'), 1);
    });

    test('hapus_kontak_banyak_grup', () async {
      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(id: 'dm-x', name: 'X', roomType: 'normal'),
        _roomMap(id: 'grp-a', name: 'Grup A', roomType: 'group', isGroup: true),
        _roomMap(id: 'grp-b', name: 'Grup B', roomType: 'group', isGroup: true),
        _roomMap(id: 'grp-c', name: 'Grup C', roomType: 'group', isGroup: true),
      ]);
      await _seedMessage(db, id: 'mx', roomId: 'dm-x');
      await _seedMessage(db, id: 'ma', roomId: 'grp-a');
      await _seedMessage(db, id: 'mb', roomId: 'grp-b');
      await _seedMessage(db, id: 'mc', roomId: 'grp-c');

      final repo = ContactRepository(
        fakeSupabase,
        privateContactRepo: _FakePrivateContactRepo(),
        chatRepository: chatRepo,
        deleteContactRpcOverride: (_, mode) async => {
          'deleted': true,
          'history_mode': mode.rpcValue,
          'deleted_room_ids': ['dm-x'],
          'cleared_room_ids': <String>[],
          'preserved_guardian_room_ids': <String>[],
        },
      );

      await repo.deleteContact('peer-x', historyMode: ContactHistoryDeleteMode.bothSides);

      expect(await _countRows(db, 'local_rooms_cache', 'dm-x'), 0);
      for (final grp in const ['grp-a', 'grp-b', 'grp-c']) {
        expect(await _countRows(db, 'local_rooms_cache', grp), 1);
        expect(await _countRows(db, 'local_messages', grp), 1);
      }
    });

    test('hapus_kontak_tanpa_room_bersama', () async {
      final cleaned = <String>[];
      final repo = ContactRepository(
        fakeSupabase,
        privateContactRepo: _FakePrivateContactRepo(),
        chatRepository: chatRepo,
        deleteContactRpcOverride: (_, mode) async => {
          'deleted': true,
          'history_mode': mode.rpcValue,
          'deleted_room_ids': <String>[],
          'cleared_room_ids': <String>[],
          'preserved_guardian_room_ids': <String>[],
        },
        purgeRoomLocalOverride: (roomId) async => cleaned.add(roomId),
      );

      final result = await repo.deleteContact('peer-empty');
      expect(result.deleted, isTrue);
      expect(result.historyMode, ContactHistoryDeleteMode.selfOnly);
      expect(cleaned, isEmpty);
    });

    test('hapus_kontak_rpc_gagal_tidak_ada_sukses_palsu', () async {
      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(id: 'dm-keep-on-err', name: 'Peer', roomType: 'normal'),
      ]);
      await _seedMessage(db, id: 'm-err', roomId: 'dm-keep-on-err');

      final cleaned = <String>[];
      final repo = ContactRepository(
        fakeSupabase,
        privateContactRepo: _FakePrivateContactRepo(),
        chatRepository: chatRepo,
        deleteContactRpcOverride: (_, _) async {
          throw const PostgrestException(message: 'server down', code: '50000');
        },
        purgeRoomLocalOverride: (roomId) async => cleaned.add(roomId),
      );

      await expectLater(
        () => repo.deleteContact('peer-err'),
        throwsA(isA<PostgrestException>()),
      );
      expect(cleaned, isEmpty);
      expect(await _countRows(db, 'local_rooms_cache', 'dm-keep-on-err'), 1);
      expect(await _countRows(db, 'local_messages', 'dm-keep-on-err'), 1);
    });

    test('hapus_kontak_legal_hold_error_ramah', () {
      final msg = ContactRepository.formatDeleteContactError(
        Exception(
          'LEGAL_HOLD_BLOCKED: Penghapusan kontak diblokir sementara karena penahanan bukti hukum aktif.',
        ),
      );
      expect(msg, contains('penahanan hukum'));
      expect(msg, contains('Kontak tidak bisa dihapus'));
      expect(msg.toLowerCase(), isNot(contains('penghapusan akun')));
      expect(msg.toLowerCase(), isNot(contains('akun anda')));
    });

    testWidgets('hapus_massal_sebagian_gagal_dilaporkan', (tester) async {
      final nowUtc = DateTime.utc(2026, 12, 26, 1, 0);
      final contactsNotifier = _PartialFailContactsNotifier(
        [
          ContactItem(
            id: 'c1',
            contactUserId: 'user-ani',
            username: 'ani',
            displayName: 'Ani',
            createdAt: nowUtc,
            roomId: 'room-ani',
          ),
          ContactItem(
            id: 'c2',
            contactUserId: 'user-budi',
            username: 'budi',
            displayName: 'Budi',
            createdAt: nowUtc.subtract(const Duration(minutes: 5)),
            roomId: 'room-budi',
          ),
        ],
        legalHoldIds: {'user-budi'},
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith(
              (_) => _FakeAuthNotifier(
                AuthState(unlockMode: AuthUnlockMode.master, isPinSet: true),
              ),
            ),
            contactRepositoryProvider.overrideWithValue(_FakeContactRepo()),
            userContactsProvider.overrideWith((_) => contactsNotifier),
            nearbyFriendsProvider.overrideWith((_) => _FakeNearbyFriendsNotifier()),
          ],
          child: const MaterialApp(home: ContactListScreen()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.longPress(find.text('Ani'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pilih Beberapa'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Budi'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('contact_bulk_delete_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Hapus Kontak'));
      await tester.pumpAndSettle();

      expect(contactsNotifier.calls, hasLength(2));
      expect(find.textContaining('1 kontak terhapus, 1 gagal (Budi)'), findsOneWidget);
      expect(find.textContaining('penahanan hukum'), findsOneWidget);
      expect(find.text('2 kontak dan riwayat privat berhasil dihapus.'), findsNothing);
    });

    testWidgets('hapus_massal_campuran_legal_hold_kontak_terhapus_pesan_menyebut_penahanan', (tester) async {
      final nowUtc = DateTime.utc(2026, 12, 26, 1, 0);
      final contactsNotifier = _PartialFailContactsNotifier(
        [
          ContactItem(
            id: 'c1',
            contactUserId: 'user-ani',
            username: 'ani',
            displayName: 'Ani',
            createdAt: nowUtc,
            roomId: 'room-ani',
          ),
          ContactItem(
            id: 'c2',
            contactUserId: 'user-budi-hold',
            username: 'budi',
            displayName: 'Budi',
            createdAt: nowUtc.subtract(const Duration(minutes: 5)),
            roomId: 'room-budi-hold',
          ),
        ],
        preservedLegalHoldRoomsByContact: const {
          'user-budi-hold': ['room-budi-hold'],
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith(
              (_) => _FakeAuthNotifier(
                AuthState(unlockMode: AuthUnlockMode.master, isPinSet: true),
              ),
            ),
            contactRepositoryProvider.overrideWithValue(_FakeContactRepo()),
            userContactsProvider.overrideWith((_) => contactsNotifier),
            nearbyFriendsProvider.overrideWith((_) => _FakeNearbyFriendsNotifier()),
          ],
          child: const MaterialApp(home: ContactListScreen()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.longPress(find.text('Ani'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pilih Beberapa'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Budi'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('contact_bulk_delete_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Hapus Kontak'));
      await tester.pumpAndSettle();

      expect(contactsNotifier.calls, hasLength(2));
      expect(
        find.text(
          '2 kontak berhasil dihapus. Riwayat privat sebagian kontak dipertahankan karena penahanan bukti hukum.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('hapus_kontak_tunggal_legal_hold_pesan_prioritas_penahanan', (tester) async {
      final nowUtc = DateTime.utc(2026, 12, 26, 1, 0);
      final contactsNotifier = _PartialFailContactsNotifier(
        [
          ContactItem(
            id: 'c1',
            contactUserId: 'user-hold',
            username: 'rina',
            displayName: 'Rina',
            isGuardian: true,
            createdAt: nowUtc,
            roomId: 'room-hold',
          ),
        ],
        preservedLegalHoldRoomsByContact: const {
          'user-hold': ['room-hold'],
        },
        preservedGuardianRoomsByContact: const {
          'user-hold': ['room-guard'],
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith(
              (_) => _FakeAuthNotifier(
                AuthState(unlockMode: AuthUnlockMode.master, isPinSet: true),
              ),
            ),
            contactRepositoryProvider.overrideWithValue(_FakeContactRepo()),
            userContactsProvider.overrideWith((_) => contactsNotifier),
            nearbyFriendsProvider.overrideWith((_) => _FakeNearbyFriendsNotifier()),
          ],
          child: const MaterialApp(home: ContactListScreen()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.longPress(find.text('Rina'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Hapus Kontak'));
      await tester.pumpAndSettle();

      // Centang hapus kedua sisi agar sekaligus memverifikasi prioritas pesan hold
      // di atas pesan mode/guardian.
      await tester.tap(find.byKey(const Key('delete_contact_both_sides_checkbox')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Hapus Kontak'));
      await tester.pumpAndSettle();

      expect(contactsNotifier.calls, [
        ('user-hold', ContactHistoryDeleteMode.bothSides),
      ]);
      expect(
        find.text(
          'Kontak dihapus. Riwayat privat dipertahankan karena penahanan bukti hukum.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('dialog_hapus_kontak_satu_checkbox_bawaan_tidak_tercentang', (tester) async {
      ContactHistoryDeleteMode? lastResult;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  ElevatedButton(
                    onPressed: () async {
                      lastResult = await MekaarDialog.showDeleteContactConfirmation(
                        context: context,
                        title: 'Hapus Kontak Rina?',
                        contactName: 'Rina',
                        isActiveGuardian: true,
                      );
                    },
                    child: const Text('Buka Dialog Tunggal'),
                  ),
                  ElevatedButton(
                    onPressed: () async {
                      lastResult = await MekaarDialog.showDeleteContactConfirmation(
                        context: context,
                        title: 'Hapus 2 Kontak?',
                        isBulk: true,
                      );
                    },
                    child: const Text('Buka Dialog Massal'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      // 1. Bawaan tidak tercentang -> tepat 1 checkbox, tombol selalu 'Hapus Kontak', hasil selfOnly
      await tester.tap(find.text('Buka Dialog Tunggal'));
      await tester.pumpAndSettle();
      expect(find.byType(CheckboxListTile), findsOneWidget);
      final bothTile = tester.widget<CheckboxListTile>(
        find.byKey(const Key('delete_contact_both_sides_checkbox')),
      );
      expect(bothTile.value, isFalse);
      expect(bothTile.onChanged, isNotNull);
      expect(find.text('Hapus juga riwayat privat untuk Rina'), findsOneWidget);
      expect(
        find.textContaining('Kontak dan undangan dihapus dari kedua daftar.'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Tanpa centang, riwayat privat hanya dihapus di perangkat ini dan Rina tetap melihatnya.'),
        findsOneWidget,
      );
      expect(
        find.textContaining('seluruh riwayat privat akan dihapus permanen untuk kedua pihak.'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Grup bersama dan ruang Guardian aktif tidak terpengaruh.'),
        findsOneWidget,
      );
      expect(find.text('Hapus Kontak'), findsOneWidget);
      expect(find.text('Hapus Kontak & Chat'), findsNothing);
      await tester.tap(find.text('Hapus Kontak'));
      await tester.pumpAndSettle();
      expect(lastResult, ContactHistoryDeleteMode.selfOnly);

      // 2. Centang checkbox -> tombol tetap 'Hapus Kontak', hasil bothSides
      await tester.tap(find.text('Buka Dialog Tunggal'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('delete_contact_both_sides_checkbox')));
      await tester.pumpAndSettle();
      final checkedTile = tester.widget<CheckboxListTile>(
        find.byKey(const Key('delete_contact_both_sides_checkbox')),
      );
      expect(checkedTile.value, isTrue);
      expect(find.text('Hapus Kontak'), findsOneWidget);
      expect(find.text('Hapus Kontak & Chat'), findsNothing);
      await tester.tap(find.text('Hapus Kontak'));
      await tester.pumpAndSettle();
      expect(lastResult, ContactHistoryDeleteMode.bothSides);

      // 3. Batal -> null
      await tester.tap(find.text('Buka Dialog Tunggal'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Batal'));
      await tester.pumpAndSettle();
      expect(lastResult, isNull);

      // 4. Dialog massal -> tepat 1 checkbox dengan label sasaran massal 'mereka'
      await tester.tap(find.text('Buka Dialog Massal'));
      await tester.pumpAndSettle();
      expect(find.byType(CheckboxListTile), findsOneWidget);
      expect(find.text('Hapus juga riwayat privat untuk mereka'), findsOneWidget);
      expect(find.text('Hapus Kontak'), findsOneWidget);
      await tester.tap(find.text('Hapus Kontak'));
      await tester.pumpAndSettle();
      expect(lastResult, ContactHistoryDeleteMode.selfOnly);
    });
  });

  group('Interleaving dan konvergensi sisi lawan', () {
    test('pesan_direct_masuk_saat_rpc_berjalan_tidak_menghidupkan_room', () async {
      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(id: 'dm-race', name: 'Rina', roomType: 'normal'),
        _roomMap(id: 'grp-keep', name: 'Grup', roomType: 'group', isGroup: true),
      ]);
      // Snapshot dimulai SEBELUM deleteCachedRoom dipanggil oleh deleteContact.
      final staleSnapshotGen =
          LocalMessageDatabase.instance.currentRoomsCacheGeneration;

      await chatRepo.purgeRoomLocalState('dm-race');

      // Snapshot basi tiba setelah penghapusan dengan pesan direct baru di dalamnya.
      await LocalMessageDatabase.instance.saveRoomsCache(
        [
          _roomMap(
            id: 'dm-race',
            name: 'Rina',
            roomType: 'normal',
            timestamp: '2026-12-26T02:00:00Z',
          ),
          _roomMap(id: 'grp-keep', name: 'Grup', roomType: 'group', isGroup: true),
        ],
        snapshotGeneration: staleSnapshotGen,
      );

      expect(await _countRows(db, 'local_rooms_cache', 'dm-race'), 0);
      expect(await _countRows(db, 'local_rooms_cache', 'grp-keep'), 1);
    });

    test('hapus_kontak_saat_room_direct_terbuka_tidak_crash_dan_kosong_jujur', () async {
      final nowUtc = DateTime.utc(2026, 12, 26, 1, 30);
      final openMsg = Message(
        id: 'm-open-1',
        roomId: 'dm-open',
        senderId: 'peer-open',
        content: 'rahasia',
        type: MessageType.text,
        createdAt: nowUtc,
        updatedAt: nowUtc,
      );
      final controller = StreamController<List<Message>>.broadcast();
      final emitted = <List<Message>>[];
      final sub = controller.stream.listen(emitted.add);
      addTearDown(() async {
        await sub.cancel();
        await controller.close();
      });

      chatRepo.activeRoomControllers['dm-open'] = controller;
      chatRepo.activeRoomMessagePools['dm-open'] = {'m-open-1': openMsg};
      chatRepo.decryptedContentCache['m-open-1'] = 'rahasia';

      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(id: 'dm-open', name: 'Open Peer', roomType: 'normal'),
      ]);
      await _seedMessage(db, id: 'm-open-1', roomId: 'dm-open', content: 'rahasia');
      await _seedCall(db, id: 'c-open-1', roomId: 'dm-open');

      final repo = ContactRepository(
        fakeSupabase,
        privateContactRepo: _FakePrivateContactRepo(),
        chatRepository: chatRepo,
        deleteContactRpcOverride: (_, mode) async => {
          'deleted': true,
          'history_mode': mode.rpcValue,
          'deleted_room_ids': ['dm-open'],
          'cleared_room_ids': <String>[],
          'preserved_guardian_room_ids': <String>[],
        },
      );

      await repo.deleteContact(
        'peer-open',
        historyMode: ContactHistoryDeleteMode.bothSides,
      );
      await Future<void>.delayed(Duration.zero);

      expect(chatRepo.activeRoomMessagePools['dm-open'], isEmpty);
      expect(chatRepo.decryptedContentCache.containsKey('m-open-1'), isFalse);
      expect(emitted, isNotEmpty);
      expect(emitted.last, isEmpty);
      expect(await _countRows(db, 'local_messages', 'dm-open'), 0);
      expect(await _countRows(db, 'local_calls', 'dm-open'), 0);
      expect(await _countRows(db, 'local_rooms_cache', 'dm-open'), 0);
    });

    test('hapus_bersamaan_dari_kedua_sisi_idempoten', () async {
      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(id: 'dm-idem', name: 'Peer', roomType: 'normal'),
      ]);
      await _seedMessage(db, id: 'm-idem', roomId: 'dm-idem');

      var callCount = 0;
      final repo = ContactRepository(
        fakeSupabase,
        privateContactRepo: _FakePrivateContactRepo(),
        chatRepository: chatRepo,
        deleteContactRpcOverride: (_, mode) async {
          callCount++;
          if (callCount == 1) {
            return {
              'deleted': true,
              'history_mode': mode.rpcValue,
              'deleted_room_ids': ['dm-idem'],
              'cleared_room_ids': <String>[],
              'preserved_guardian_room_ids': <String>[],
            };
          }
          return {
            'deleted': false,
            'history_mode': mode.rpcValue,
            'deleted_room_ids': <String>[],
            'cleared_room_ids': <String>[],
            'preserved_guardian_room_ids': <String>[],
          };
        },
      );

      final first = await repo.deleteContact(
        'peer-idem',
        historyMode: ContactHistoryDeleteMode.bothSides,
      );
      final second = await repo.deleteContact(
        'peer-idem',
        historyMode: ContactHistoryDeleteMode.bothSides,
      );

      expect(first.deleted, isTrue);
      expect(first.deletedRoomIds, ['dm-idem']);
      expect(second.deleted, isFalse);
      expect(second.localCleanupRoomIds, isEmpty);
      expect(await _countRows(db, 'local_rooms_cache', 'dm-idem'), 0);
    });

    test('sisi_lawan_reload_inbox_membersihkan_room_bilateral_yatim_beserta_pesan_lokal_grup_utuh', () async {
      SharedPreferences.setMockInitialValues({
        'hidden_call_ids_dm-orphan': ['c-orphan'],
        'hidden_call_ids_grp-stay': ['c-grp'],
      });
      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(id: 'dm-orphan', name: 'Ex Contact', roomType: 'normal'),
        _roomMap(id: 'dm-self', name: 'Catatan Saya', roomType: 'self_device'),
        _roomMap(id: 'grp-stay', name: 'Grup Tetap', roomType: 'group', isGroup: true),
        _roomMap(id: 'grp-pruned', name: 'Grup Keluar', roomType: 'group', isGroup: true),
      ]);
      await _seedMessage(db, id: 'm-orphan', roomId: 'dm-orphan');
      await _seedCall(db, id: 'c-orphan', roomId: 'dm-orphan');
      await _seedMessage(db, id: 'm-self', roomId: 'dm-self');
      await _seedMessage(db, id: 'm-grp-stay', roomId: 'grp-stay');
      await _seedCall(db, id: 'c-grp', roomId: 'grp-stay');
      await _seedMessage(db, id: 'm-grp-pruned', roomId: 'grp-pruned');

      // 1. Gagal muat dari server tidak menghapus cache apa pun.
      final failingRepo = _ThrowingGetRoomsChatRepo(fakeSupabase);
      await expectLater(() => failingRepo.getRooms(), throwsStateError);
      expect(await _countRows(db, 'local_rooms_cache', 'dm-orphan'), 1);
      expect(await _countRows(db, 'local_messages', 'dm-orphan'), 1);

      // 2. Snapshot otoritatif penuh hanya menyisakan grp-stay.
      final prunedBilateral = await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(id: 'grp-stay', name: 'Grup Tetap', roomType: 'group', isGroup: true),
      ]);
      expect(prunedBilateral, ['dm-orphan']);

      await chatRepo.purgeOrphanedBilateralRoomsLocalData(prunedBilateral);

      expect(await _countRows(db, 'local_rooms_cache', 'dm-orphan'), 0);
      expect(await _countRows(db, 'local_messages', 'dm-orphan'), 0);
      expect(await _countRows(db, 'local_calls', 'dm-orphan'), 0);
      expect(await _countRows(db, 'local_rooms_cache', 'grp-stay'), 1);
      expect(await _countRows(db, 'local_messages', 'grp-stay'), 1);
      expect(await _countRows(db, 'local_calls', 'grp-stay'), 1);
      // self_device dan group tidak masuk daftar pembersihan pesan bilateral yatim.
      expect(await _countRows(db, 'local_messages', 'dm-self'), 1);
      expect(await _countRows(db, 'local_messages', 'grp-pruned'), 1);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('hidden_call_ids_dm-orphan'), isNull);
      expect(prefs.getStringList('hidden_call_ids_grp-stay'), ['c-grp']);
    });

    test('pesan_direct_masuk_saat_rpc_berjalan_pada_pasangan_legal_hold_room_utuh', () async {
      await LocalMessageDatabase.instance.saveRoomsCache([
        _roomMap(id: 'dm-hold-race', name: 'Rina Hold', roomType: 'normal'),
      ]);
      await _seedMessage(db, id: 'm-hold-1', roomId: 'dm-hold-race', content: 'bukti lama');

      final snapshotGen =
          LocalMessageDatabase.instance.currentRoomsCacheGeneration;

      final repo = ContactRepository(
        fakeSupabase,
        privateContactRepo: _FakePrivateContactRepo(),
        chatRepository: chatRepo,
        deleteContactRpcOverride: (_, mode) async => {
          'deleted': true,
          'history_mode': mode.rpcValue,
          'deleted_room_ids': <String>[],
          'cleared_room_ids': <String>[],
          'preserved_guardian_room_ids': <String>[],
          'preserved_legal_hold_room_ids': ['dm-hold-race'],
        },
      );

      final result = await repo.deleteContact(
        'peer-hold-race',
        historyMode: ContactHistoryDeleteMode.bothSides,
      );
      expect(result.deleted, isTrue);
      expect(result.preservedLegalHoldRoomIds, ['dm-hold-race']);
      expect(result.localCleanupRoomIds, isEmpty);

      // Pesan baru masuk bersamaan pada room legal hold tetap tersimpan utuh.
      await _seedMessage(
        db,
        id: 'm-hold-2',
        roomId: 'dm-hold-race',
        content: 'bukti baru',
        createdAt: '2026-12-26T02:00:00Z',
      );
      await LocalMessageDatabase.instance.saveRoomsCache(
        [
          _roomMap(
            id: 'dm-hold-race',
            name: 'Rina Hold',
            roomType: 'normal',
            timestamp: '2026-12-26T02:00:00Z',
          ),
        ],
        snapshotGeneration: snapshotGen,
      );

      expect(await _countRows(db, 'local_rooms_cache', 'dm-hold-race'), 1);
      expect(await _countRows(db, 'local_messages', 'dm-hold-race'), 2);
    });
  });

  group('Struktural dan kriteria mesin migrasi 194', () {
    test('contact_repository_migrasi_194_dan_probes_memenuhi_kriteria_mesin', () {
      expect(
        ContactHistoryDeleteMode.values,
        const [
          ContactHistoryDeleteMode.selfOnly,
          ContactHistoryDeleteMode.bothSides,
        ],
      );

      final dialogSrc = File(
        'lib/core/widgets/mekaar_dialog.dart',
      ).readAsStringSync();
      final deleteDialogIdx = dialogSrc.indexOf('class _MekaarDeleteContactDialog');
      expect(deleteDialogIdx, greaterThan(0));
      final deleteDialogSlice = dialogSrc.substring(deleteDialogIdx);
      expect(
        RegExp(r'CheckboxListTile\(').allMatches(deleteDialogSlice).length,
        1,
      );
      expect(dialogSrc.contains("keep('keep')"), isFalse);

      final contactRepoSrc = File(
        'lib/data/repositories/contact_repository.dart',
      ).readAsStringSync();
      expect(contactRepoSrc.contains('maybeSingle'), isFalse);
      expect(contactRepoSrc.contains("from('room_participants')"), isFalse);
      expect(
        RegExp(r"\.from\('user_contacts'\)\s*\.delete\(").hasMatch(contactRepoSrc),
        isFalse,
      );
      expect(
        RegExp(r"'delete_contact_and_chat'").allMatches(contactRepoSrc).length,
        1,
      );
      expect(contactRepoSrc, contains('preserved_legal_hold_room_ids'));

      final sql194 = File(
        'supabase/migrations/194_delete_contact_explicit_history_guardian_guard_and_skdm_no_contact.sql',
      ).readAsStringSync();
      expect(sql194, contains('DROP FUNCTION IF EXISTS public.delete_contact_and_chat(UUID);'));
      expect(sql194, contains('RETURNS JSONB'));
      expect(sql194.contains('RETURNS BOOLEAN'), isFalse);
      expect(sql194.contains("'keep'"), isFalse);
      expect(sql194.contains('_is_room_under_legal_hold'), isFalse);
      expect(sql194.contains('LEGAL_HOLD_BLOCKED'), isFalse);
      expect(sql194, contains("IF v_history_mode NOT IN ('self_only', 'both_sides') THEN"));
      expect(sql194, contains('ORDER BY p.id ASC'));
      expect(sql194, contains('FOR SHARE;'));
      expect(sql194, contains('v_has_active_guardian'));
      expect(sql194, contains('preserved_guardian_room_ids'));
      expect(sql194, contains('preserved_legal_hold_room_ids'));
      expect(sql194, contains('v_group_basis_only'));
      expect(sql194, contains('IF NOT v_group_basis_only THEN'));
      expect(sql194.contains('service_role'), isFalse);
      expect(sql194.contains("DELETE FROM public.guardians"), isFalse);
      expect(sql194.contains("room_type = 'group' AND"), isFalse);

      final probe194 = File(
        'supabase/probes/probe_hapus_kontak_194.sql',
      ).readAsStringSync();
      expect(probe194, contains('BEGIN;'));
      expect(probe194, contains('ROLLBACK;'));
      expect(probe194, contains('13 skenario'));
      expect(
        probe194.contains('01_keep_hapus_kontak_dua_arah_riwayat_dan_grup_utuh'),
        isFalse,
      );
      expect(
        probe194.contains('09_legal_hold_salah_satu_pihak_menolak_tanpa_hapus_separuh'),
        isFalse,
      );
      for (final scenario in const [
        '01_mode_keep_ditolak_tanpa_mutasi',
        '02_self_only_hapus_kontak_dan_sembunyikan_pemanggil_lawan_utuh',
        '03_both_sides_hapus_kontak_dan_room_privat_grup_utuh',
        '04_kontak_hanya_grup_bersama_grup_utuh',
        '05_guardian_aktif_dikecualikan_normal_dan_grup_sesuai_aturan',
        '06_guardian_nonaktif_bisa_dibersihkan_saat_both_sides',
        '07_bukan_kontak_tidak_mengubah_apapun',
        '08_hapus_diri_sendiri_ditolak',
        '09_legal_hold_kontak_terhapus_room_bukti_utuh_both_sides',
        '10_idempoten_penghapusan_kedua_kosong_tanpa_error',
        '11_skdm_grup_pasca_hapus_kontak_tidak_hidupkan_kontak',
        '12_anon_dan_public_tidak_bisa_execute',
        '13_legal_hold_guardian_aktif_kontak_terhapus_semua_room_utuh_self_only',
      ]) {
        expect(probe194, contains(scenario), reason: 'Skenario hilang: $scenario');
      }

      final probe188 = File(
        'supabase/probes/probe_f4_relasi_sepihak_188.sql',
      ).readAsStringSync();
      final s16Idx = probe188.lastIndexOf(
        '16_sesama_anggota_grup_aktif_direct_room_berhasil',
      );
      expect(s16Idx, greaterThan(0));
      final s16Slice = probe188.substring(s16Idx, s16Idx + 450);
      expect(s16Slice, contains('AND v_uc_after = 0'));
    });
  });
}
