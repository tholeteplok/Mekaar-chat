import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/mekaar_pinned_message_bar.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/auth/services/session_reset_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FailingStore extends InMemorySharedPreferencesStore {
  _FailingStore() : super.empty();
  final Set<String> failKeys = {};

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (failKeys.any(key.contains)) return false;
    return super.setValue(valueType, key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final slate = NewDeviceCleanSlateService.instance;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('C26 keputusan durabel + ambigu', () {
    test('writeDecision gagal tidak diklaim durabel', () async {
      final store = _FailingStore();
      SharedPreferencesStorePlatform.instance = store;
      store.failKeys.add('clean_slate_state_v2');
      final ok = await slate.writeDecision(
        userId: 'u-fail',
        decision: CleanSlateDecision.notNeeded,
      );
      expect(ok, isFalse);
      expect(await slate.readDecision('u-fail'), isNull);
    });

    test(
      'execute gagal tulis keputusan = belum selesai, pending utuh',
      () async {
        final store = _FailingStore();
        SharedPreferencesStorePlatform.instance = store;
        const uid = 'u-exec-fail';
        final t0 = DateTime.utc(2027, 1, 2);
        expect(
          await slate.writePendingCleanSlate(
            userId: uid,
            resetStartedAtUtc: t0,
          ),
          isTrue,
        );
        store.failKeys.add('clean_slate_state_v2');
        final res = await slate.execute(
          userId: uid,
          ports: NewDeviceCleanSlatePorts(
            fetchAllRoomScopes: () async => const [
              ResetRoomScope(roomId: 'r1', isGroup: false),
            ],
            fetchServerTimeStrict: () async => t0,
            markServerRoomReset: (_, at) async =>
                RoomResetMarkerResult.cleared(at),
            deleteLocalRoomMessagesUpTo: (_, _) async {},
            clearLocalRoomCacheSummaryUpTo: (_, _) async {},
            deleteLocalRoomCallsUpTo: (_, _) async {},
            ensureIdentity: () async {},
            checkLocalIdentityState: () async =>
                LocalIdentityStorageState.provenAbsent,
            checkLocalEd25519IdentityState: () async =>
                LocalIdentityStorageState.provenAbsent,
          ),
        );
        expect(res.completed, isFalse);
        expect(await slate.readPendingCleanSlate(uid), equals(t0));
      },
    );

    test(
      'kill sesudah signUp: intent + akun tercipta sesudahnya = fresh',
      () async {
        final started = DateTime.utc(2027, 1, 2, 10);
        await slate.writeRegistrationIntent(
          'Baru@Contoh.id',
          startedAtUtc: started,
        );
        final proof = await slate.proveAccountFreshness(
          userId: 'u-proof',
          nowUtc: DateTime.utc(2027, 1, 2, 11),
          email: 'baru@contoh.id',
          accountCreatedAtUtc: started.add(const Duration(seconds: 3)),
          hasUsername: true,
          hasServerKeys: false,
          newDeviceLogin: false,
        );
        expect(proof, CleanSlateAccountProof.provenFresh);
      },
    );

    test(
      'intent registrasi akun lama = existing, tanpa intent tanpa bukti = ambigu',
      () async {
        final started = DateTime.utc(2027, 1, 2, 10);
        await slate.writeRegistrationIntent(
          'lama@contoh.id',
          startedAtUtc: started,
        );
        expect(
          await slate.proveAccountFreshness(
            userId: 'u-proof',
            nowUtc: DateTime.utc(2027, 1, 2, 11),
            email: 'lama@contoh.id',
            accountCreatedAtUtc: DateTime.utc(2026, 1, 1),
            hasUsername: true,
            hasServerKeys: false,
            newDeviceLogin: false,
          ),
          CleanSlateAccountProof.provenExisting,
        );
        SharedPreferences.setMockInitialValues({});
        expect(
          await slate.proveAccountFreshness(
            userId: 'u-proof',
            nowUtc: DateTime.utc(2027, 1, 2, 11),
            email: 'x@contoh.id',
            accountCreatedAtUtc: DateTime.utc(2027, 1, 2),
            hasUsername: false,
            hasServerKeys: false,
            newDeviceLogin: false,
          ),
          CleanSlateAccountProof.ambiguous,
        );
      },
    );

    test(
      'kill Google: intent OAuth membedakan fresh vs lama vs ambigu',
      () async {
        final started = DateTime.utc(2027, 1, 2, 10);
        await slate.writeOAuthIntent(startedAtUtc: started);
        expect(
          await slate.proveAccountFreshness(
            userId: 'u-proof',
            nowUtc: DateTime.utc(2027, 1, 2, 11),
            email: 'g@contoh.id',
            accountCreatedAtUtc: started.add(const Duration(minutes: 1)),
            hasUsername: false,
            hasServerKeys: false,
            newDeviceLogin: false,
          ),
          CleanSlateAccountProof.provenFresh,
        );
        expect(
          await slate.proveAccountFreshness(
            userId: 'u-proof',
            nowUtc: DateTime.utc(2027, 1, 2, 11),
            email: 'g@contoh.id',
            accountCreatedAtUtc: DateTime.utc(2026, 6, 1),
            hasUsername: false,
            hasServerKeys: false,
            newDeviceLogin: false,
          ),
          CleanSlateAccountProof.provenExisting,
        );
        expect(
          await slate.proveAccountFreshness(
            userId: 'u-proof',
            nowUtc: DateTime.utc(2027, 1, 2, 11),
            email: 'g@contoh.id',
            accountCreatedAtUtc: null,
            hasUsername: false,
            hasServerKeys: false,
            newDeviceLogin: false,
          ),
          CleanSlateAccountProof.ambiguous,
        );
      },
    );

    test('pending cutoff pra-ack tidak bergeser pada resume', () async {
      const uid = 'u-ack';
      final t0 = DateTime.utc(2027, 1, 2, 9);
      final first = await slate.ensurePendingCutoff(
        userId: uid,
        fetchServerTimeStrict: () async => t0,
      );
      final resumed = await slate.ensurePendingCutoff(
        userId: uid,
        fetchServerTimeStrict: () async => t0.add(const Duration(hours: 3)),
      );
      expect(first, equals(t0));
      expect(resumed, equals(t0));
      slate.clearOnboardingArmed(uid);
    });
  });

  group('C27 retroaktif', () {
    test('error baca deteksi kotor tidak menandai selesai', () async {
      const uid = 'u-detect-err';
      final res = await slate.evaluateAndRunRetroactiveCleanSlate(
        userId: uid,
        isMasterSession: true,
        serverKeyUpdatedAtUtc: DateTime.utc(2027, 1, 1),
        serverNowUtc: DateTime.utc(2027, 1, 2),
        localFingerprintsMatchServer: true,
        readableNonSentinelCountAtOrBeforeCutoff: 0,
        hasDirtyPreCutoffHistory: false,

        hasServerPreCutoffEncryptedHistory: false,
        dirtyDetectionUnknown: true,
        fetchAllRoomScopes: () async => const [],
        markServerRoomAtCutoff: (_, c) async =>
            RoomResetMarkerResult.cleared(c),
        deleteLocalRoomMessagesUpTo: (_, _) async {},
        clearLocalRoomCacheSummaryUpTo: (_, _) async {},
        deleteLocalRoomCallsUpTo: (_, _) async {},
      );
      expect(res.status, RetroactiveCleanSlateStatus.failed);
      expect(await slate.isRetroactiveDone(uid), isFalse);
    });

    test('sidik jari kosong/korup tidak cocok', () {
      expect(E2eeService.publicKeyFingerprintsMatch('', ''), isFalse);
      expect(
        E2eeService.publicKeyFingerprintsMatch('!!!bukan-b64!!!', '@@@'),
        isFalse,
      );
      final key = base64Encode(List<int>.filled(32, 7));
      expect(E2eeService.publicKeyFingerprintsMatch(key, key), isTrue);
    });

    test('media content kosong terhitung terbaca, sentinel tak terbaca', () {
      final media = LocalMessageDatabase.classifyLocalRowForCleanSlate(
        content: '',
        msgType: 'image',
        mediaUrl: 'https://contoh/foto.jpg',
      );
      expect(media.readable, isTrue);
      final mediaNoUrl = LocalMessageDatabase.classifyLocalRowForCleanSlate(
        content: '',
        msgType: 'video',
        mediaUrl: null,
      );
      expect(mediaNoUrl.readable, isTrue);
      final sentinel = LocalMessageDatabase.classifyLocalRowForCleanSlate(
        content: E2eeService.undecryptableSentinel,
        msgType: 'text',
        mediaUrl: null,
      );
      expect(sentinel.unreadable, isTrue);
      expect(sentinel.readable, isFalse);
    });
  });

  group('C28 gerbang publish + cache Ed + forceReset', () {
    tearDown(() {
      E2eeService.instance.resetCacheForTest();
      slate.clearOnboardingArmed('u-gate');
    });

    test('publish identitas lama tertahan saat armed', () async {
      final e2ee = E2eeService.instance;
      final pub = base64Encode(List<int>.filled(32, 3));
      e2ee.currentUserIdOverrideForTest = 'u-gate';
      e2ee.debugSetIdentityStateForTest(publicKeyB64: pub, isFreshKey: true);
      var updates = 0;
      e2ee.fetchOwnProfileRowOverrideForTest = (_) async => {
        'e2ee_public_key': null,
        'ed25519_identity_key': null,
      };
      e2ee.updateOwnProfileRowOverrideForTest = (_, patch) async {
        updates++;
        return {'id': 'u-gate', ...patch};
      };
      e2ee.getEd25519PublicKeyB64OverrideForTest = () async =>
          base64Encode(List<int>.filled(32, 4));
      slate.markOnboardingArmed('u-gate');
      await e2ee.reconcileOwnIdentityWithServer();
      expect(updates, 0);
    });

    test('retry publish-pending kunci sama tidak menggeser cutoff', () async {
      FlutterSecureStorage.setMockInitialValues({});
      final e2ee = E2eeService.instance;
      final keyPair = await X25519().newKeyPair();
      final pub = base64Encode((await keyPair.extractPublicKey()).bytes);
      final ed = base64Encode(List<int>.filled(32, 6));
      e2ee.currentUserIdOverrideForTest = 'u-pending';
      e2ee.skipCleanSlateCheckForTest = true;
      e2ee.debugSetIdentityStateForTest(
        identity: keyPair,
        publicKeyB64: pub,
        isFreshKey: true,
      );
      var updates = 0;
      e2ee.fetchOwnProfileRowOverrideForTest = (_) async => {
        'e2ee_public_key': pub,
        'ed25519_identity_key': ed,
        'e2ee_key_updated_at': '2027-01-01T00:00:00Z',
      };
      e2ee.updateOwnProfileRowOverrideForTest = (_, patch) async {
        updates++;
        return {'id': 'u-pending', ...patch};
      };
      e2ee.getEd25519PublicKeyB64OverrideForTest = () async => ed;
      final status = await e2ee.reconcileOwnIdentityWithServer();
      expect(updates, 0, reason: 'tidak ada update e2ee_key_updated_at');
      expect(status.isSynced, isTrue);
    });

    test('cache Ed25519 tidak lolos gerbang armed', () async {
      final group = GroupE2eeService.instance;
      slate.markOnboardingArmed('u-ed-cache');
      await expectLater(
        group.getOrGenerateIdentityKeyPair(userId: 'u-ed-cache'),
        throwsA(isA<E2eeStorageReadException>()),
      );
      slate.clearOnboardingArmed('u-ed-cache');
    });

    test('forceReset tertahan saat pending clean slate', () async {
      const uid = 'u-force';
      await slate.writePendingCleanSlate(
        userId: uid,
        resetStartedAtUtc: DateTime.utc(2027, 1, 2),
      );
      await expectLater(
        E2eeService.instance.forceResetIdentity(userIdForTest: uid),
        throwsA(isA<E2eeUnavailableException>()),
      );
      await slate.clearPendingCleanSlate(userId: uid);
    });
  });

  group('C29 manual hanya tak terbaca + permukaan fail-closed', () {
    test(
      'manual cleanup hanya menyembunyikan tak terbaca, held dilewati',
      () async {
        final hidden = <String>[];
        final deleted = <String>[];
        final res = await slate.executeManualUnreadableCleanup(
          cutoffUtc: DateTime.utc(2027, 1, 2),
          unreadableRefs: [
            (
              id: 'm-sentinel-1',
              roomId: 'r1',
              createdAt: DateTime.utc(2027, 1, 1),
            ),
            (
              id: 'm-sentinel-2',
              roomId: 'r-held',
              createdAt: DateTime.utc(2027, 1, 1),
            ),
          ],
          isRoomHeld: (roomId) async => roomId == 'r-held',
          hideMessageStrict: (id, roomId) async => hidden.add(id),
          deleteLocalByIds: (ids) async => deleted.addAll(ids),
          clearUnreadableSummaryPreview: (_) async {},
        );
        expect(res.completed, isTrue);
        expect(hidden, equals(['m-sentinel-1']));
        expect(deleted, equals(['m-sentinel-1']));
        expect(res.heldRoomCount, 1);
      },
    );

    test('pin metadata tak diketahui fail-closed', () {
      expect(
        shouldShowPinnedMessageBanner(
          pinnedMessageId: 'p1',
          pinnedMessageCreatedAt: DateTime.utc(2027, 1, 2),
          myHistoryClearedAt: null,
          historyClearedKnown: false,
        ),
        isFalse,
      );
      expect(
        shouldShowPinnedMessageBanner(
          pinnedMessageId: 'p1',
          pinnedMessageCreatedAt: DateTime.utc(2027, 1, 2),
          myHistoryClearedAt: null,
          historyClearedKnown: true,
        ),
        isTrue,
      );
    });

    test(
      'inbox metadata tak diketahui: pratinjau/unread fail-closed',
      () async {
        final repo = ChatRepository(SupabaseService());
        final rooms = await repo.parseInboxRpcResultForTest(
          rpcList: [
            {
              'id': 'room-unknown',
              'name': 'Kontak',
              'isGroup': false,
              'unreadCount': 5,
              'timestamp': '2027-01-02T00:00:00Z',
              'lastMessage': {
                'id': 'm1',
                'senderId': 'peer',
                'content': 'halo lama',
                'msgType': 'text',
              },
            },
          ],
          userId: 'u-me',
          fetchHistoryClearedMetaOverride: (_) async => {},
        );
        expect(rooms.single['unreadCount'], 0);
        expect(rooms.single['lastMessage'], 'Mulai percakapan...');
        expect(rooms.single['timestamp'], isNull);
      },
    );
  });

  group('C27/C29 DB lokal', () {
    late Database db;

    setUpAll(sqfliteFfiInit);

    setUp(() async {
      db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: 1,
          singleInstance: false,
          onCreate: (database, _) async {
            await database.execute('''
              CREATE TABLE local_messages (
                id TEXT PRIMARY KEY, room_id TEXT, sender_id TEXT,
                content TEXT, media_url TEXT, msg_type TEXT,
                is_view_once INTEGER DEFAULT 0, is_opened INTEGER DEFAULT 0,
                opened_at TEXT, reply_to_id TEXT,
                is_deleted INTEGER DEFAULT 0,
                is_silent_deleted INTEGER DEFAULT 0,
                auto_delete_at TEXT, edited_at TEXT, reactions TEXT,
                created_at TEXT, updated_at TEXT,
                is_encrypted INTEGER DEFAULT 0,
                encryption_version INTEGER DEFAULT 0,
                is_control_event INTEGER DEFAULT 0,
                is_forwarded INTEGER DEFAULT 0
              )''');
            await database.execute('''
              CREATE TABLE local_rooms_cache (
                room_id TEXT PRIMARY KEY, room_type TEXT, chat_name TEXT,
                avatar_url TEXT, other_user_id TEXT,
                is_guardian INTEGER DEFAULT 0, is_muted INTEGER DEFAULT 0,
                is_archived INTEGER DEFAULT 0, unread_count INTEGER DEFAULT 0,
                is_group INTEGER DEFAULT 0, member_count INTEGER DEFAULT 0,
                scheduled_wipe_mode TEXT, scheduled_wipe_time TEXT,
                scheduled_wipe_target_at TEXT, local_last_read_at TEXT,
                raw_json TEXT, updated_at TEXT
              )''');
          },
        ),
      );
      LocalMessageDatabase.instance.setDatabaseForTest(db, ftsAvailable: false);
    });

    tearDown(() async {
      LocalMessageDatabase.instance.setDatabaseForTest(null);
      await db.close();
    });

    Future<void> insertMsg(
      String id,
      String content,
      String type,
      String createdAt, {
      String? mediaUrl,
    }) async {
      await db.insert('local_messages', {
        'id': id,
        'room_id': 'r1',
        'sender_id': 'peer',
        'content': content,
        'media_url': mediaUrl,
        'msg_type': type,
        'created_at': createdAt,
        'updated_at': createdAt,
        'reactions': '[]',
      });
    }

    test('deteksi kotor dari pesan lokal, media terbaca dihitung', () async {
      final cutoff = DateTime.utc(2027, 1, 2);
      await insertMsg(
        'm-media',
        '',
        'image',
        '2027-01-01T00:00:00Z',
        mediaUrl: 'https://contoh/a.jpg',
      );
      expect(
        await LocalMessageDatabase.instance
            .countReadableNonSentinelMessagesUpTo(cutoff),
        1,
      );
      expect(
        await LocalMessageDatabase.instance.detectDirtyPreCutoffHistory(cutoff),
        DirtyHistoryDetection.dirty,
      );
    });

    test('sentinel pasca-cutoff jujur bukan kotor, pra-cutoff kotor', () async {
      final cutoff = DateTime.utc(2027, 1, 2);
      await insertMsg(
        'm-new-sentinel',
        E2eeService.undecryptableSentinel,
        'text',
        '2027-01-03T00:00:00Z',
      );
      expect(
        await LocalMessageDatabase.instance.detectDirtyPreCutoffHistory(cutoff),
        DirtyHistoryDetection.clean,
      );
      await insertMsg(
        'm-old-sentinel',
        E2eeService.undecryptableSentinel,
        'text',
        '2027-01-01T00:00:00Z',
      );
      expect(
        await LocalMessageDatabase.instance.detectDirtyPreCutoffHistory(cutoff),
        DirtyHistoryDetection.dirty,
      );
      final refs = await LocalMessageDatabase.instance
          .listUnreadableLocalMessages(cutoffUtc: cutoff);
      // C29: sentinel pasca-cutoff selamat, hanya pra-cutoff terdaftar.
      expect(refs.map((r) => r.id), equals(['m-old-sentinel']));
    });

    test(
      'daftar cache + pencarian metadata tak diketahui fail-closed',
      () async {
        await insertMsg(
          'm1',
          'halo rahasia lama',
          'text',
          '2027-01-01T00:00:00Z',
        );
        await db.insert('local_rooms_cache', {
          'room_id': 'r1',
          'room_type': 'direct',
          'chat_name': 'Kontak',
          'raw_json': jsonEncode({
            'id': 'r1',
            'name': 'Kontak',
            'lastMessage': 'halo rahasia lama',
            'timestamp': '2027-01-01T00:00:00Z',
            'unreadCount': 3,
          }),
          'updated_at': '2027-01-01T00:00:00Z',
        });
        final rooms = await LocalMessageDatabase.instance.getCachedRooms();
        expect(rooms.single['lastMessage'], '');
        expect(rooms.single['unreadCount'], 0);
        final found = await LocalMessageDatabase.instance
            .searchMessagesAcrossRooms(query: 'rahasia');
        expect(found, isEmpty);
        // Sesudah meta diketahui tanpa batas, permukaan tampil lagi.
        await LocalMessageDatabase.instance.saveRoomHistoryClearedMeta(
          'r1',
          null,
        );
        final foundAfter = await LocalMessageDatabase.instance
            .searchMessagesAcrossRooms(query: 'rahasia');
        expect(foundAfter.map((m) => m.id), equals(['m1']));
      },
    );
  });
}
