import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/features/auth/screens/splash_screen.dart';
import 'package:mekaar_chat/features/auth/services/master_session_bootstrap.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/auth/services/session_reset_service.dart';
import 'package:mekaar_chat/features/chat/providers/message_notification_listener.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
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
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('C25 splash bypass guest persisten + vault', () {
    test('guest persisten menang, tak terbaca fail-closed, master lolos', () {
      expect(
        SplashScreen.resolvePinBypassSession(
          authGuestActive: false,
          persistentUnlockMode: 'decoy',
        ),
        PinBypassSession.guest,
      );
      expect(
        SplashScreen.resolvePinBypassSession(
          authGuestActive: true,
          persistentUnlockMode: 'master',
        ),
        PinBypassSession.guest,
      );
      expect(
        SplashScreen.resolvePinBypassSession(
          authGuestActive: false,
          persistentUnlockMode: null,
        ),
        PinBypassSession.blockedUnknown,
      );
      expect(
        SplashScreen.resolvePinBypassSession(
          authGuestActive: false,
          persistentUnlockMode: 'master',
        ),
        PinBypassSession.master,
      );
    });

    test('vault setup gagal tidak senyap: false, sukses true', () async {
      final failed = await MasterSessionBootstrap.openVaultForSession(
        pin: '123456',
        space: VaultSpace.master,
        deriveOverride: (_, _) async => throw StateError('storage'),
        openOverride: (_, _, _) async {},
      );
      expect(failed, isFalse);
      var openedSpace = VaultSpace.guest;
      final ok = await MasterSessionBootstrap.openVaultForSession(
        pin: '123456',
        space: VaultSpace.master,
        deriveOverride: (_, _) async => 'kunci-uji',
        openOverride: (_, space, _) async => openedSpace = space,
      );
      expect(ok, isTrue);
      expect(openedSpace, VaultSpace.master);
    });

    testWidgets(
      'prepareSession guest menutup slot vault master, master vault-gagal tetap terkunci',
      (tester) async {
        late WidgetRef capturedRef;
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) {
                    capturedRef = ref;
                    return const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        );
        capturedRef.read(unlockedVaultSlotsProvider.notifier).state = {
          1,
          2,
          3,
        };
        capturedRef.read(privateVaultUnlockedProvider.notifier).state = true;

        await tester.runAsync(
          () => MasterSessionBootstrap.prepareSession(
            capturedRef,
            isDecoy: true,
          isDuress: false,
            reloadLocalRooms: false,
            triggerPurge: false,
          ),
        );
        expect(capturedRef.read(unlockedVaultSlotsProvider), isEmpty);
        expect(capturedRef.read(privateVaultUnlockedProvider), isFalse);

        await tester.runAsync(
          () => MasterSessionBootstrap.prepareSession(
            capturedRef,
            isDecoy: false,
          isDuress: false,
            reloadLocalRooms: false,
            triggerPurge: false,
            vaultOpened: false,
          ),
        );
        expect(capturedRef.read(unlockedVaultSlotsProvider), isEmpty);
        expect(capturedRef.read(privateVaultUnlockedProvider), isFalse);
      },
    );
  });

  group('C26 satu record keputusan+pending, intent terikat', () {
    test('keputusan fresh menghapus pending atomik, pending tak mendahului',
        () async {
      const uid = 'u-atomic';
      final t0 = DateTime.utc(2027, 1, 2, 9);
      expect(
        await slate.writePendingCleanSlate(
          userId: uid,
          resetStartedAtUtc: t0,
        ),
        isTrue,
      );
      expect(await slate.readPendingCleanSlate(uid), equals(t0));
      expect(
        await slate.writeDecision(
          userId: uid,
          decision: CleanSlateDecision.freshRegistration,
        ),
        isTrue,
      );
      expect(await slate.readPendingCleanSlate(uid), isNull);
      expect(
        await slate.readDecision(uid),
        CleanSlateDecision.freshRegistration,
      );
      expect(await slate.shouldSkipBackgroundIdentityInit(uid), isFalse);
      // C26 penutup: pending TIDAK menimpa keputusan yang sudah ada.
      expect(
        await slate.writePendingCleanSlate(
          userId: uid,
          resetStartedAtUtc: t0,
        ),
        isFalse,
      );
      expect(
        await slate.readDecision(uid),
        CleanSlateDecision.freshRegistration,
      );
      expect(await slate.readPendingCleanSlate(uid), isNull);
    });

    test('warisan v1 keputusan+pending: keputusan menang', () async {
      const uid = 'u-legacy';
      SharedPreferences.setMockInitialValues({
        NewDeviceCleanSlateService.decisionKeyFor(uid):
            CleanSlateDecision.freshRegistration.name,
        NewDeviceCleanSlateService.pendingKeyFor(uid): jsonEncode({
          'reset_started_at': DateTime.utc(2027, 1, 2).toIso8601String(),
        }),
      });
      expect(await slate.readPendingCleanSlate(uid), isNull);
      expect(await slate.hasPendingCleanSlate(uid), isFalse);
      expect(await slate.shouldSkipBackgroundIdentityInit(uid), isFalse);
    });

    test('tulis keputusan gagal: pending utuh, keputusan tidak diklaim',
        () async {
      final store = _FailingStore();
      SharedPreferencesStorePlatform.instance = store;
      const uid = 'u-atomic-fail';
      final t0 = DateTime.utc(2027, 1, 2, 9);
      expect(
        await slate.writePendingCleanSlate(
          userId: uid,
          resetStartedAtUtc: t0,
        ),
        isTrue,
      );
      store.failKeys.add('clean_slate_state_v2');
      expect(
        await slate.writeDecision(
          userId: uid,
          decision: CleanSlateDecision.freshRegistration,
        ),
        isFalse,
      );
      store.failKeys.clear();
      expect(await slate.readDecision(uid), isNull);
      expect(await slate.readPendingCleanSlate(uid), equals(t0));
    });

    test('clearPending hasil dihormati: gagal false dan pending hidup',
        () async {
      final store = _FailingStore();
      SharedPreferencesStorePlatform.instance = store;
      const uid = 'u-clear-fail';
      final t0 = DateTime.utc(2027, 1, 2, 9);
      await slate.writePendingCleanSlate(userId: uid, resetStartedAtUtc: t0);
      store.failKeys.add('clean_slate_state_v2');
      expect(await slate.clearPendingCleanSlate(userId: uid), isFalse);
      store.failKeys.clear();
      expect(await slate.readPendingCleanSlate(uid), equals(t0));
      expect(await slate.clearPendingCleanSlate(userId: uid), isTrue);
      expect(await slate.readPendingCleanSlate(uid), isNull);
    });

    test('intent kedaluwarsa tidak jadi fresh palsu dan dibersihkan',
        () async {
      final started = DateTime.utc(2027, 1, 1, 10);
      await slate.writeOAuthIntent(startedAtUtc: started);
      final proof = await slate.proveAccountFreshness(
        userId: 'u-expired',
        email: 'g@contoh.id',
        accountCreatedAtUtc: started.add(const Duration(minutes: 1)),
        hasUsername: false,
        hasServerKeys: false,
        newDeviceLogin: false,
        nowUtc: started.add(const Duration(days: 2)),
      );
      expect(proof, CleanSlateAccountProof.ambiguous);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString(NewDeviceCleanSlateService.oauthIntentKey),
        isNull,
      );
    });

    test('intent terikat user pertama, user lain tidak fresh', () async {
      final started = DateTime.utc(2027, 1, 2, 10);
      await slate.writeOAuthIntent(startedAtUtc: started);
      Future<CleanSlateAccountProof> prove(String uid) =>
          slate.proveAccountFreshness(
            userId: uid,
            email: 'g@contoh.id',
            accountCreatedAtUtc: started.add(const Duration(minutes: 1)),
            hasUsername: false,
            hasServerKeys: false,
            newDeviceLogin: false,
            nowUtc: started.add(const Duration(hours: 1)),
          );
      expect(await prove('u-first'), CleanSlateAccountProof.provenFresh);
      expect(await prove('u-second'), CleanSlateAccountProof.ambiguous);
    });

    test('skew/jendela: dekat sebelum dan jauh sesudah intent ambigu',
        () async {
      final started = DateTime.utc(2027, 1, 2, 10);
      await slate.writeRegistrationIntent(
        'skew@contoh.id',
        startedAtUtc: started,
      );
      Future<CleanSlateAccountProof> prove(DateTime created) =>
          slate.proveAccountFreshness(
            userId: 'u-skew',
            email: 'skew@contoh.id',
            accountCreatedAtUtc: created,
            hasUsername: false,
            hasServerKeys: false,
            newDeviceLogin: false,
            nowUtc: started.add(const Duration(hours: 2)),
          );
      expect(
        await prove(started.subtract(const Duration(hours: 1))),
        CleanSlateAccountProof.ambiguous,
      );
      expect(
        await prove(started.add(const Duration(hours: 2))),
        CleanSlateAccountProof.ambiguous,
      );
      expect(
        await prove(DateTime.utc(2026, 1, 1)),
        CleanSlateAccountProof.provenExisting,
      );
    });
  });

  group('C27 sentinel server-saja + ringkasan pasca-cutoff', () {
    Future<RetroactiveCleanSlateResult> evaluate({
      required String uid,
      required bool localDirty,
      required bool? serverProbe,
      DateTime? cutoff,
    }) {
      return slate.evaluateAndRunRetroactiveCleanSlate(
        userId: uid,
        isMasterSession: true,
        serverKeyUpdatedAtUtc: cutoff ?? DateTime.utc(2027, 1, 2),
        serverNowUtc: DateTime.utc(2027, 1, 3),
        localFingerprintsMatchServer: true,
        readableNonSentinelCountAtOrBeforeCutoff: 0,
        hasDirtyPreCutoffHistory: localDirty,
        hasServerPreCutoffEncryptedHistory: serverProbe,
        fetchAllRoomScopes: () async => const [
          ResetRoomScope(roomId: 'r1', isGroup: false),
        ],
        markServerRoomAtCutoff: (_, c) async =>
            RoomResetMarkerResult.cleared(c),
        deleteLocalRoomMessagesUpTo: (_, _) async {},
        clearLocalRoomCacheSummaryUpTo: (_, _) async {},
        deleteLocalRoomCallsUpTo: (_, _) async {},
      );
    }

    test('lokal bersih + sentinel server terdeteksi = dibersihkan', () async {
      final res = await evaluate(
        uid: 'u-server-only',
        localDirty: false,
        serverProbe: true,
      );
      expect(res.status, RetroactiveCleanSlateStatus.cleaned);
      expect(await slate.isRetroactiveDone('u-server-only'), isTrue);
    });

    test('probe belum tuntas: gagal, tidak ditandai selesai permanen',
        () async {
      final res = await evaluate(
        uid: 'u-probe-unknown',
        localDirty: false,
        serverProbe: null,
      );
      expect(res.status, RetroactiveCleanSlateStatus.failed);
      expect(await slate.isRetroactiveDone('u-probe-unknown'), isFalse);
    });

    test('cutoff tak diketahui + lokal bersih: tidak ditandai selesai',
        () async {
      final res = await slate.evaluateAndRunRetroactiveCleanSlate(
        userId: 'u-no-cutoff',
        isMasterSession: true,
        serverKeyUpdatedAtUtc: null,
        serverNowUtc: DateTime.utc(2027, 1, 3),
        localFingerprintsMatchServer: false,
        readableNonSentinelCountAtOrBeforeCutoff: 1,
        hasDirtyPreCutoffHistory: false,
        hasServerPreCutoffEncryptedHistory: null,
        fetchAllRoomScopes: () async => const [],
        markServerRoomAtCutoff: (_, c) async =>
            RoomResetMarkerResult.cleared(c),
        deleteLocalRoomMessagesUpTo: (_, _) async {},
        clearLocalRoomCacheSummaryUpTo: (_, _) async {},
        deleteLocalRoomCallsUpTo: (_, _) async {},
      );
      expect(res.status, RetroactiveCleanSlateStatus.failed);
      expect(await slate.isRetroactiveDone('u-no-cutoff'), isFalse);
    });

    test('retroaktif held: bersih sebagian, tidak ditandai selesai',
        () async {
      final res = await slate.evaluateAndRunRetroactiveCleanSlate(
        userId: 'u-retro-held',
        isMasterSession: true,
        serverKeyUpdatedAtUtc: DateTime.utc(2027, 1, 2),
        serverNowUtc: DateTime.utc(2027, 1, 3),
        localFingerprintsMatchServer: true,
        readableNonSentinelCountAtOrBeforeCutoff: 0,
        hasDirtyPreCutoffHistory: true,
        hasServerPreCutoffEncryptedHistory: true,
        fetchAllRoomScopes: () async => const [
          ResetRoomScope(roomId: 'r-held', isGroup: false),
          ResetRoomScope(roomId: 'r-clean', isGroup: false),
        ],
        markServerRoomAtCutoff: (roomId, c) async => roomId == 'r-held'
            ? const RoomResetMarkerResult.held()
            : RoomResetMarkerResult.cleared(c),
        deleteLocalRoomMessagesUpTo: (_, _) async {},
        clearLocalRoomCacheSummaryUpTo: (_, _) async {},
        deleteLocalRoomCallsUpTo: (_, _) async {},
      );
      expect(res.status, RetroactiveCleanSlateStatus.cleaned);
      expect(res.heldRoomCount, 1);
      expect(await slate.isRetroactiveDone('u-retro-held'), isFalse);
    });

    test('terbukti bersih lokal+server: selesai ditandai', () async {
      final res = await evaluate(
        uid: 'u-proven-clean',
        localDirty: false,
        serverProbe: false,
      );
      expect(res.status, RetroactiveCleanSlateStatus.skippedNoDirtyHistory);
      expect(await slate.isRetroactiveDone('u-proven-clean'), isTrue);
    });
  });

  group('C28 forceReset/resolve menahan belum-dievaluasi', () {
    tearDown(() => E2eeService.instance.resetCacheForTest());

    test('forceReset belum-dievaluasi identitas absen tertahan', () async {
      var patched = false;
      await expectLater(
        E2eeService.instance.forceResetIdentity(
          userIdForTest: 'u-unevaluated',
          profilePatchForTest: (_, _) async {
            patched = true;
            return null;
          },
        ),
        throwsA(isA<E2eeUnavailableException>()),
      );
      expect(patched, isFalse);
    });

    test('resolve conflict belum-dievaluasi tertahan sebelum ensure',
        () async {
      E2eeService.instance.currentUserIdOverrideForTest = 'u-unevaluated-2';
      await expectLater(
        E2eeService.instance
            .resolveIdentityConflictByPublishingThisDevice(),
        throwsA(isA<E2eeUnavailableException>()),
      );
    });

    test('forceReset sesudah keputusan terekam tidak ditahan gerbang',
        () async {
      await slate.writeDecision(
        userId: 'u-evaluated',
        decision: CleanSlateDecision.notNeeded,
      );
      var patched = false;
      await expectLater(
        E2eeService.instance.forceResetIdentity(
          userIdForTest: 'u-evaluated',
          profilePatchForTest: (_, _) async {
            patched = true;
            return null;
          },
        ),
        throwsStateError,
      );
      expect(patched, isTrue);
    });
  });

  group('C29 manual terikat cutoff + gerbang emisi', () {
    test('sentinel pasca-cutoff dan tanpa timestamp selamat', () async {
      final cutoff = DateTime.utc(2027, 1, 2);
      final hidden = <String>[];
      final res = await slate.executeManualUnreadableCleanup(
        cutoffUtc: cutoff,
        unreadableRefs: [
          (id: 'old', roomId: 'r1', createdAt: DateTime.utc(2027, 1, 1)),
          (id: 'new', roomId: 'r1', createdAt: DateTime.utc(2027, 1, 3)),
          (id: 'unknown-ts', roomId: 'r1', createdAt: null),
        ],
        isRoomHeld: (_) async => false,
        hideMessageStrict: (id, _) async => hidden.add(id),
        deleteLocalByIds: (_) async {},
        clearUnreadableSummaryPreview: (_) async {},
      );
      expect(hidden, equals(['old']));
      expect(res.preservedCount, 2);
    });

    test('gerbang emisi: pra-cutoff/unknown ditolak, pasca lolos', () {
      final cutoff = DateTime.utc(2027, 1, 2);
      expect(
        cutoffAllowsNotificationEmission(
          metaKnown: true,
          historyClearedAt: cutoff,
          createdAtUtc: DateTime.utc(2027, 1, 1),
        ),
        isFalse,
      );
      expect(
        cutoffAllowsNotificationEmission(
          metaKnown: false,
          historyClearedAt: null,
          createdAtUtc: DateTime.utc(2027, 1, 3),
        ),
        isFalse,
      );
      expect(
        cutoffAllowsNotificationEmission(
          metaKnown: true,
          historyClearedAt: cutoff,
          createdAtUtc: null,
        ),
        isFalse,
      );
      expect(
        cutoffAllowsNotificationEmission(
          metaKnown: true,
          historyClearedAt: cutoff,
          createdAtUtc: DateTime.utc(2027, 1, 3),
        ),
        isTrue,
      );
      expect(
        cutoffAllowsNotificationEmission(
          metaKnown: true,
          historyClearedAt: null,
          createdAtUtc: DateTime.utc(2027, 1, 1),
        ),
        isTrue,
      );
    });
  });

  group('C27/C29 DB lokal ringkasan, limit, riwayat panggilan', () {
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
                is_deleted INTEGER DEFAULT 0,
                is_silent_deleted INTEGER DEFAULT 0,
                is_control_event INTEGER DEFAULT 0,
                created_at TEXT, updated_at TEXT
              )''');
            await database.execute('''
              CREATE TABLE local_rooms_cache (
                room_id TEXT PRIMARY KEY, raw_json TEXT, updated_at TEXT
              )''');
            await database.execute('''
              CREATE TABLE local_calls (
                id TEXT PRIMARY KEY, room_id TEXT, caller_id TEXT,
                receiver_id TEXT, call_type TEXT, status TEXT,
                started_at TEXT, ended_at TEXT,
                duration_seconds INTEGER DEFAULT 0,
                created_at TEXT, updated_at TEXT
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

    test('ringkasan sentinel pasca-cutoff bukan kotor, pra kotor', () async {
      final cutoff = DateTime.utc(2027, 1, 2);
      await db.insert('local_rooms_cache', {
        'room_id': 'r1',
        'raw_json': jsonEncode({
          'lastMessage': E2eeService.undecryptableSentinel,
          'timestamp': '2027-01-03T00:00:00Z',
        }),
        'updated_at': '2027-01-03T00:00:00Z',
      });
      expect(
        await LocalMessageDatabase.instance.detectDirtyPreCutoffHistory(cutoff),
        DirtyHistoryDetection.clean,
      );
      await db.update(
        'local_rooms_cache',
        {
          'raw_json': jsonEncode({
            'lastMessage': E2eeService.undecryptableSentinel,
            'timestamp': '2027-01-01T00:00:00Z',
          }),
        },
        where: 'room_id = ?',
        whereArgs: ['r1'],
      );
      expect(
        await LocalMessageDatabase.instance.detectDirtyPreCutoffHistory(cutoff),
        DirtyHistoryDetection.dirty,
      );
    });

    test('limit manual sesudah filter: terbaca awal tidak memakan kuota',
        () async {
      final cutoff = DateTime.utc(2027, 1, 2);
      for (var i = 0; i < 5; i++) {
        await db.insert('local_messages', {
          'id': 'readable-$i',
          'room_id': 'r1',
          'sender_id': 'peer',
          'content': 'halo $i',
          'msg_type': 'text',
          'created_at': '2027-01-01T00:0$i:00Z',
          'updated_at': '2027-01-01T00:0$i:00Z',
        });
      }
      for (var i = 0; i < 3; i++) {
        await db.insert('local_messages', {
          'id': 'sentinel-$i',
          'room_id': 'r1',
          'sender_id': 'peer',
          'content': E2eeService.undecryptableSentinel,
          'msg_type': 'text',
          'created_at': '2027-01-01T01:0$i:00Z',
          'updated_at': '2027-01-01T01:0$i:00Z',
        });
      }
      await db.insert('local_messages', {
        'id': 'sentinel-new',
        'room_id': 'r1',
        'sender_id': 'peer',
        'content': E2eeService.undecryptableSentinel,
        'msg_type': 'text',
        'created_at': '2027-01-03T00:00:00Z',
        'updated_at': '2027-01-03T00:00:00Z',
      });
      final refs = await LocalMessageDatabase.instance
          .listUnreadableLocalMessages(cutoffUtc: cutoff, limit: 2);
      expect(refs.map((r) => r.id), equals(['sentinel-0', 'sentinel-1']));
    });

    test('riwayat panggilan pra-cutoff terfilter, pasca tampil', () async {
      final cutoff = DateTime.utc(2027, 1, 2);
      for (final (id, ts) in [
        ('call-old', '2027-01-01T00:00:00Z'),
        ('call-new', '2027-01-03T00:00:00Z'),
      ]) {
        await db.insert('local_calls', {
          'id': id,
          'room_id': 'r1',
          'caller_id': 'peer',
          'receiver_id': 'me',
          'call_type': 'voice',
          'status': 'missed',
          'created_at': ts,
          'updated_at': ts,
        });
      }
      final calls = await LocalMessageDatabase.instance.getCallsForRoom(
        'r1',
        historyClearedAt: cutoff,
      );
      expect(calls.map((c) => c.id), equals(['call-new']));
    });
  });
}
