import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/auth/services/session_reset_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSupabaseService extends Fake implements SupabaseService {
  _FakeSupabaseService(this.uid);
  final String? uid;
  @override
  String? get currentUserId => uid;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final slate = NewDeviceCleanSlateService.instance;
  final t0 = DateTime.utc(2027, 1, 2, 9);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('C26 korup tipe prefs + manual korup identitas ada', () {
    test(
      'state bukan String: ambigu, notNeeded ditolak, fresh menyembuhkan',
      () async {
        for (final corrupt in <Object>[
          true,
          42,
          1.5,
          ['x'],
        ]) {
          const uid = 'u-type-corrupt';
          SharedPreferences.setMockInitialValues({
            NewDeviceCleanSlateService.stateKeyFor(uid): corrupt,
          });
          expect(
            await slate.hasCorruptAmbiguousState(uid),
            isTrue,
            reason: 'tipe ${corrupt.runtimeType}',
          );
          expect(await slate.readDecision(uid), isNull);
          expect(
            await slate.writeDecision(
              userId: uid,
              decision: CleanSlateDecision.notNeeded,
            ),
            isFalse,
          );
          expect(await slate.hasCorruptAmbiguousState(uid), isTrue);
          // Pilihan manual akun baru wajib bisa keluar dari kebuntuan.
          expect(
            await slate.writeDecision(
              userId: uid,
              decision: CleanSlateDecision.freshRegistration,
            ),
            isTrue,
          );
          expect(
            await slate.readDecision(uid),
            CleanSlateDecision.freshRegistration,
          );
          expect(await slate.hasCorruptAmbiguousState(uid), isFalse);
        }
      },
    );

    test(
      'legacy bukan String: ambigu, completed manual menyembuhkan',
      () async {
        const uid = 'u-legacy-type-corrupt';
        SharedPreferences.setMockInitialValues({
          NewDeviceCleanSlateService.decisionKeyFor(uid): 7,
          NewDeviceCleanSlateService.pendingKeyFor(uid): true,
        });
        expect(await slate.hasCorruptAmbiguousState(uid), isTrue);
        expect(
          await slate.writeDecision(
            userId: uid,
            decision: CleanSlateDecision.completed,
          ),
          isTrue,
        );
        expect(await slate.readDecision(uid), CleanSlateDecision.completed);
      },
    );

    NewDeviceCleanSlatePorts portsPresent({required void Function() onFetch}) {
      return NewDeviceCleanSlatePorts(
        fetchAllRoomScopes: () async {
          onFetch();
          return const [
            ResetRoomScope(roomId: 'r1', isGroup: false, otherUserId: 'u2'),
          ];
        },
        fetchServerTimeStrict: () async => t0,
        markServerRoomReset: (_, _) async => RoomResetMarkerResult.cleared(t0),
        deleteLocalRoomMessagesUpTo: (_, _) async {},
        clearLocalRoomCacheSummaryUpTo: (_, _) async {},
        deleteLocalRoomCallsUpTo: (_, _) async {},
        ensureIdentity: () async {},
        checkLocalIdentityState: () async => LocalIdentityStorageState.present,
        checkLocalEd25519IdentityState: () async =>
            LocalIdentityStorageState.present,
      );
    }

    test('manual bersih record korup + identitas ada: tidak buntu', () async {
      const uid = 'u-corrupt-manual-clean';
      SharedPreferences.setMockInitialValues({
        NewDeviceCleanSlateService.stateKeyFor(uid): true,
      });
      var fetched = false;
      final result = await slate.execute(
        userId: uid,
        ports: portsPresent(onFetch: () => fetched = true),
      );
      expect(fetched, isTrue);
      expect(result.completed, isTrue, reason: result.errorMessage);
      expect(await slate.readDecision(uid), CleanSlateDecision.completed);
      expect(await slate.hasCorruptAmbiguousState(uid), isFalse);
    });

    test(
      'identitas ada tanpa korup/pending: tetap batal, nol sentuh room',
      () async {
        const uid = 'u-present-clean';
        var fetched = false;
        final result = await slate.execute(
          userId: uid,
          ports: portsPresent(onFetch: () => fetched = true),
        );
        expect(result.completed, isFalse);
        expect(fetched, isFalse);
        expect(await slate.readDecision(uid), isNull);
      },
    );
  });

  group('C27 scopes kosong palsu + paginasi asumsi halaman penuh', () {
    test('fetchAllUserRoomScopes tanpa sesi melempar, bukan kosong', () async {
      final repo = ChatRepository(_FakeSupabaseService(null));
      await expectLater(repo.fetchAllUserRoomScopes(), throwsStateError);
      final repoEmpty = ChatRepository(_FakeSupabaseService(''));
      await expectLater(repoEmpty.fetchAllUserRoomScopes(), throwsStateError);
    });

    test(
      'server membatasi halaman di bawah pageSize: tetap terkumpul semua',
      () async {
        final all = List<int>.generate(5, (i) => i);
        final rows = await ChatRepository.fetchPaginatedRows<int>(
          pageSize: 500,
          fetchPage: (from, to) async {
            // Batas baris server 2, apa pun rentang yang diminta.
            final end = from + 2 > all.length ? all.length : from + 2;
            if (from >= all.length) return const [];
            return all.sublist(from, end);
          },
        );
        expect(rows, all);
      },
    );

    test(
      'halaman dobel (range diabaikan server) melempar, bukan loop/palsu',
      () async {
        await expectLater(
          ChatRepository.fetchPaginatedRows<int>(
            pageSize: 2,
            keyOf: (v) => '$v',
            fetchPage: (from, to) async => [1, 2],
          ),
          throwsStateError,
        );
      },
    );

    test('halaman melebihi pageSize melempar', () async {
      await expectLater(
        ChatRepository.fetchPaginatedRows<int>(
          pageSize: 2,
          fetchPage: (from, to) async => [1, 2, 3],
        ),
        throwsStateError,
      );
    });
  });

  group('C29 manual lokal + sentinel server sebelum selesai permanen', () {
    ({String id, String roomId, DateTime? createdAt}) ref(
      String id, {
      String roomId = 'r1',
      DateTime? createdAt,
    }) => (
      id: id,
      roomId: roomId,
      createdAt: createdAt ?? t0.subtract(const Duration(days: 1)),
    );

    test('sentinel server-saja ikut disembunyikan, baru selesai', () async {
      final serverRefs = [ref('srv-1'), ref('srv-2')];
      final hidden = <String>[];
      var serverFetches = 0;
      final result = await slate.executeManualCleanupComplete(
        cutoffUtc: t0,
        fetchLocalBatch: (_) async => const [],
        fetchServerUnreadableRefs: () async {
          serverFetches++;
          return serverRefs.where((r) => !hidden.contains(r.id)).toList();
        },
        isRoomHeld: (_) async => false,
        hideMessageStrict: (id, _) async => hidden.add(id),
        deleteLocalByIds: (_) async {},
        clearUnreadableSummaryPreview: (_) async {},
      );
      expect(hidden, containsAll(['srv-1', 'srv-2']));
      expect(
        serverFetches,
        greaterThanOrEqualTo(2),
        reason: 'verifikasi ulang sesudah penyembunyian',
      );
      expect(result.completed, isTrue, reason: result.errorMessage);
      expect(result.hasMoreRemaining, isFalse);
    });

    test('probe server gagal: belum selesai, tidak permanen', () async {
      final result = await slate.executeManualCleanupComplete(
        cutoffUtc: t0,
        fetchLocalBatch: (_) async => const [],
        fetchServerUnreadableRefs: () async => throw StateError('offline'),
        isRoomHeld: (_) async => false,
        hideMessageStrict: (_, _) async {},
        deleteLocalByIds: (_) async {},
        clearUnreadableSummaryPreview: (_) async {},
      );
      expect(result.completed, isFalse);
      expect(result.hasMoreRemaining, isTrue);
    });

    test('sentinel server tetap muncul sesudah hide: belum selesai', () async {
      final result = await slate.executeManualCleanupComplete(
        cutoffUtc: t0,
        fetchLocalBatch: (_) async => const [],
        // Server tidak mengakui hide (atau sentinel baru pra-cutoff tiba).
        fetchServerUnreadableRefs: () async => [ref('srv-stuck')],
        isRoomHeld: (_) async => false,
        hideMessageStrict: (_, _) async {},
        deleteLocalByIds: (_) async {},
        clearUnreadableSummaryPreview: (_) async {},
      );
      expect(result.completed, isFalse);
      expect(result.hasMoreRemaining, isTrue);
    });

    test('sentinel server di room held: belum selesai, nol hide', () async {
      var hides = 0;
      final result = await slate.executeManualCleanupComplete(
        cutoffUtc: t0,
        fetchLocalBatch: (_) async => const [],
        fetchServerUnreadableRefs: () async => [ref('srv-held')],
        isRoomHeld: (_) async => true,
        hideMessageStrict: (_, _) async => hides++,
        deleteLocalByIds: (_) async {},
        clearUnreadableSummaryPreview: (_) async {},
      );
      expect(hides, 0);
      expect(result.completed, isFalse);
      expect(result.heldRoomCount, 1);
    });

    test('reaksi: gerbang cutoff tanpa pengecualian decoy/guest', () {
      // Struktural pendamping perilaku guest di
      // reactions_overlay_and_notif_contract_test: tiga titik gerbang
      // reaksi tidak boleh kembali mengecualikan sesi decoy/guest.
      final listener = File(
        'lib/features/chat/providers/message_notification_listener.dart',
      ).readAsStringSync();
      final repo = File(
        'lib/data/repositories/chat_repository.dart',
      ).readAsStringSync();
      final enqueueStart = listener.indexOf(
        'Future<void> _enqueueReactionAfterCutoffGate',
      );
      final deliverStart = listener.indexOf(
        'Future<void> _deliverCoalescedReaction',
      );
      final enqueue = listener.substring(enqueueStart, deliverStart);
      final deliver = listener.substring(
        deliverStart,
        listener.indexOf('static bool shouldNotify', deliverStart),
      );
      expect(enqueue, isNot(contains('isDecoy')));
      expect(deliver, isNot(contains('isDecoy')));
      final applyStart = repo.indexOf(
        'mutasi reaksi ditahan SEBELUM gerbang cutoff',
      );
      final apply = repo.substring(
        applyStart,
        repo.indexOf('var reactionNewlyAdded', applyStart),
      );
      expect(apply, isNot(contains('isDecoy')));
    });
  });
}
