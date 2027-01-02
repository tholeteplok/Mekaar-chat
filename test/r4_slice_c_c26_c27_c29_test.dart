import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_control_events.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/screens/new_device_onboarding_screen.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/auth/services/session_reset_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;

class _FakeSupabaseService extends Fake implements SupabaseService {
  @override
  String? get currentUserId => 'u-me';
}

class _StubE2ee extends Fake implements E2eeService {
  @override
  Future<LocalIdentityStorageState> checkLocalIdentityState({
    String? userId,
  }) async => LocalIdentityStorageState.present;
}

class _StubGroupE2ee extends GroupE2eeService {
  @override
  Future<LocalIdentityStorageState> checkLocalEd25519IdentityState({
    String? userId,
  }) async => LocalIdentityStorageState.present;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final slate = NewDeviceCleanSlateService.instance;
  final t0 = DateTime.utc(2027, 1, 2, 9);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('C26 pending tidak menimpa keputusan/cutoff', () {
    test(
      'writePending sesudah tiap keputusan ditolak, keputusan utuh',
      () async {
        for (final decision in CleanSlateDecision.values) {
          final uid = 'u-dec-${decision.name}';
          expect(
            await slate.writeDecision(userId: uid, decision: decision),
            isTrue,
          );
          expect(
            await slate.writePendingCleanSlate(
              userId: uid,
              resetStartedAtUtc: t0,
            ),
            isFalse,
          );
          expect(await slate.readDecision(uid), decision);
          expect(await slate.readPendingCleanSlate(uid), isNull);
        }
      },
    );

    test(
      'cutoff pending durabel tidak digeser, tulis sama idempoten',
      () async {
        const uid = 'u-pending-sticky';
        expect(
          await slate.writePendingCleanSlate(
            userId: uid,
            resetStartedAtUtc: t0,
          ),
          isTrue,
        );
        expect(
          await slate.writePendingCleanSlate(
            userId: uid,
            resetStartedAtUtc: t0.add(const Duration(hours: 1)),
          ),
          isFalse,
        );
        expect(await slate.readPendingCleanSlate(uid), t0);
        expect(
          await slate.writePendingCleanSlate(
            userId: uid,
            resetStartedAtUtc: t0,
          ),
          isTrue,
        );
      },
    );

    test('keputusan berbeda tidak saling menimpa', () async {
      const uid = 'u-decision-race';
      expect(
        await slate.writeDecision(
          userId: uid,
          decision: CleanSlateDecision.freshRegistration,
        ),
        isTrue,
      );
      expect(
        await slate.writeDecision(
          userId: uid,
          decision: CleanSlateDecision.notNeeded,
        ),
        isFalse,
      );
      expect(
        await slate.readDecision(uid),
        CleanSlateDecision.freshRegistration,
      );
    });

    test('notNeeded tidak menghapus pending yang hidup', () async {
      const uid = 'u-notneeded-pending';
      await slate.writePendingCleanSlate(userId: uid, resetStartedAtUtc: t0);
      expect(
        await slate.writeDecision(
          userId: uid,
          decision: CleanSlateDecision.notNeeded,
        ),
        isFalse,
      );
      expect(await slate.readPendingCleanSlate(uid), t0);
      expect(await slate.readDecision(uid), isNull);
    });

    test(
      'execute dengan keputusan ada gagal jujur tanpa menyentuh room',
      () async {
        const uid = 'u-exec-decided';
        await slate.writeDecision(
          userId: uid,
          decision: CleanSlateDecision.completed,
        );
        var fetched = false;
        final result = await slate.execute(
          userId: uid,
          ports: NewDeviceCleanSlatePorts(
            fetchAllRoomScopes: () async {
              fetched = true;
              return const [];
            },
            fetchServerTimeStrict: () async => t0,
            markServerRoomReset: (_, _) async =>
                RoomResetMarkerResult.cleared(t0),
            deleteLocalRoomMessagesUpTo: (_, _) async {},
            clearLocalRoomCacheSummaryUpTo: (_, _) async {},
            deleteLocalRoomCallsUpTo: (_, _) async {},
            ensureIdentity: () async {},
          ),
        );
        expect(result.completed, isFalse);
        expect(fetched, isFalse);
        expect(await slate.readDecision(uid), CleanSlateDecision.completed);
      },
    );
  });

  group('C26 record v2 korup jatuh ke legacy/ambigu manual', () {
    const corruptVariants = <String>[
      '{bukan json',
      '["array"]',
      '{"decision":"aneh","pending_cutoff":null}',
      '{"decision":null,"pending_cutoff":"bukan-tanggal"}',
      '{"decision":null}',
      '{"pending_cutoff":null}',
    ];

    test('korup + warisan keputusan: keputusan legacy menang', () async {
      const uid = 'u-corrupt-legacy-dec';
      SharedPreferences.setMockInitialValues({
        NewDeviceCleanSlateService.stateKeyFor(uid): '{korup',
        NewDeviceCleanSlateService.decisionKeyFor(uid):
            CleanSlateDecision.completed.name,
        NewDeviceCleanSlateService.pendingKeyFor(uid): jsonEncode({
          'reset_started_at': t0.toIso8601String(),
        }),
      });
      expect(await slate.readDecision(uid), CleanSlateDecision.completed);
      expect(await slate.readPendingCleanSlate(uid), isNull);
      expect(await slate.hasCorruptAmbiguousState(uid), isFalse);
      expect(await slate.shouldSkipBackgroundIdentityInit(uid), isFalse);
      expect(
        await slate.writePendingCleanSlate(userId: uid, resetStartedAtUtc: t0),
        isFalse,
      );
    });

    test('korup + warisan pending: pending legacy hidup', () async {
      const uid = 'u-corrupt-legacy-pending';
      SharedPreferences.setMockInitialValues({
        NewDeviceCleanSlateService.stateKeyFor(uid):
            '{"decision":"aneh","pending_cutoff":null}',
        NewDeviceCleanSlateService.pendingKeyFor(uid): jsonEncode({
          'reset_started_at': t0.toIso8601String(),
        }),
      });
      expect(await slate.readPendingCleanSlate(uid), t0);
      expect(await slate.hasCorruptAmbiguousState(uid), isFalse);
      expect(await slate.shouldSkipBackgroundIdentityInit(uid), isTrue);
    });

    test('korup tanpa warisan: ambigu, bukan bersih diam-diam', () async {
      for (var i = 0; i < corruptVariants.length; i++) {
        final uid = 'u-corrupt-$i';
        SharedPreferences.setMockInitialValues({
          NewDeviceCleanSlateService.stateKeyFor(uid): corruptVariants[i],
        });
        expect(await slate.hasCorruptAmbiguousState(uid), isTrue);
        expect(await slate.readDecision(uid), isNull);
        expect(await slate.readPendingCleanSlate(uid), isNull);
        // Identitas lokal ada pun tetap ditahan sampai pilihan manual.
        expect(
          await slate.shouldSkipBackgroundIdentityInit(
            uid,
            checkLocalIdentityState: () async =>
                LocalIdentityStorageState.present,
            checkLocalEd25519IdentityState: () async =>
                LocalIdentityStorageState.present,
          ),
          isTrue,
        );
        // Jalur otomatis tidak menimpa record korup.
        expect(
          await slate.ensurePendingCutoff(
            userId: uid,
            fetchServerTimeStrict: () async => t0,
          ),
          isNull,
        );
        expect(await slate.clearPendingCleanSlate(userId: uid), isFalse);
        expect(
          await slate.writeDecision(
            userId: uid,
            decision: CleanSlateDecision.notNeeded,
          ),
          isFalse,
        );
        final prefs = await SharedPreferences.getInstance();
        expect(
          prefs.getString(NewDeviceCleanSlateService.stateKeyFor(uid)),
          corruptVariants[i],
        );
        // Resolusi manual eksplisit menyembuhkan record.
        expect(
          await slate.writeDecision(
            userId: uid,
            decision: CleanSlateDecision.freshRegistration,
          ),
          isTrue,
        );
        expect(await slate.hasCorruptAmbiguousState(uid), isFalse);
      }
    });

    test('warisan v1 korup saja juga ambigu', () async {
      const uid = 'u-legacy-corrupt';
      SharedPreferences.setMockInitialValues({
        NewDeviceCleanSlateService.pendingKeyFor(uid): '{korup',
      });
      expect(await slate.hasCorruptAmbiguousState(uid), isTrue);
      expect(await slate.shouldSkipBackgroundIdentityInit(uid), isTrue);
    });

    test('onboarding korup -> pilihan manual walau identitas ada', () async {
      const uid = 'u-corrupt-onboarding';
      SharedPreferences.setMockInitialValues({
        NewDeviceCleanSlateService.stateKeyFor(uid): '{korup',
      });
      final decision = await shouldShowNewDeviceOnboarding(
        authState: AuthState(
          user: User(
            id: uid,
            appMetadata: const {},
            userMetadata: const {},
            aud: 'authenticated',
            createdAt: '2026-01-01T00:00:00Z',
          ),
        ),
        e2ee: _StubE2ee(),
        groupE2ee: _StubGroupE2ee(),
        fetchServerTimeStrict: () async => t0,
      );
      expect(decision, NewDeviceOnboardingDecision.needsManualChoice);
      slate.clearOnboardingArmed(uid);
    });
  });

  group('C27 paginasi penuh sebelum bersih permanen', () {
    test('2500 baris halaman 500 terkumpul seluruhnya', () async {
      final all = List<int>.generate(2500, (i) => i);
      var calls = 0;
      final rows = await ChatRepository.fetchPaginatedRows<int>(
        pageSize: 500,
        fetchPage: (from, to) async {
          calls++;
          // Simulasi batas baris server: hanya rentang diminta kembali.
          return all.sublist(from, to + 1 > all.length ? all.length : to + 1);
        },
      );
      expect(rows, all);
      expect(calls, 6); // 5 halaman penuh + 1 halaman kosong pembukti habis
    });

    test('tepat kelipatan halaman tetap membuktikan habis', () async {
      final all = List<int>.generate(1000, (i) => i);
      final rows = await ChatRepository.fetchPaginatedRows<int>(
        pageSize: 500,
        fetchPage: (from, to) async =>
            all.sublist(from, to + 1 > all.length ? all.length : to + 1),
      );
      expect(rows, all);
    });

    test('error halaman tengah diteruskan, bukan hasil sebagian', () async {
      await expectLater(
        ChatRepository.fetchPaginatedRows<int>(
          pageSize: 2,
          fetchPage: (from, to) async {
            if (from > 0) throw StateError('server');
            return [1, 2];
          },
        ),
        throwsStateError,
      );
    });
  });

  group('C29 cap manual melanjutkan pekerjaan', () {
    List<({String id, String roomId, DateTime? createdAt})> refs(int n) =>
        List.generate(
          n,
          (i) => (
            id: 'm$i',
            roomId: 'r${i % 3}',
            createdAt: t0.subtract(const Duration(days: 1)),
          ),
        );

    test('12000 refs cap 5000: tiga batch sampai habis, selesai', () async {
      final store = refs(12000);
      final hidden = <String>[];
      var fetches = 0;
      final result = await slate.executeManualCleanupBatches(
        cutoffUtc: t0,
        fetchBatch: (limit) async {
          fetches++;
          return store.take(limit).toList();
        },
        isRoomHeld: (_) async => false,
        hideMessageStrict: (id, _) async => hidden.add(id),
        deleteLocalByIds: (ids) async =>
            store.removeWhere((r) => ids.contains(r.id)),
        clearUnreadableSummaryPreview: (_) async {},
      );
      expect(fetches, 3);
      expect(hidden.length, 12000);
      expect(store, isEmpty);
      expect(result.completed, isTrue);
      expect(result.hasMoreRemaining, isFalse);
      expect(result.clearedRoomCount, 3);
    });

    test('tepat 5000 lalu kosong: selesai sesudah batch pembukti', () async {
      final store = refs(5000);
      var fetches = 0;
      final result = await slate.executeManualCleanupBatches(
        cutoffUtc: t0,
        fetchBatch: (limit) async {
          fetches++;
          return store.take(limit).toList();
        },
        isRoomHeld: (_) async => false,
        hideMessageStrict: (_, _) async {},
        deleteLocalByIds: (ids) async =>
            store.removeWhere((r) => ids.contains(r.id)),
        clearUnreadableSummaryPreview: (_) async {},
      );
      expect(fetches, 2);
      expect(result.completed, isTrue);
      expect(result.hasMoreRemaining, isFalse);
    });

    test(
      'batch penuh held tanpa kemajuan: belum selesai, tidak loop',
      () async {
        final store = refs(5000);
        var fetches = 0;
        final result = await slate.executeManualCleanupBatches(
          cutoffUtc: t0,
          fetchBatch: (limit) async {
            fetches++;
            return store.take(limit).toList();
          },
          isRoomHeld: (_) async => true,
          hideMessageStrict: (_, _) async =>
              fail('held tidak boleh disembunyikan'),
          deleteLocalByIds: (_) async => fail('held tidak boleh dihapus'),
          clearUnreadableSummaryPreview: (_) async {},
        );
        expect(fetches, 2);
        expect(result.completed, isFalse);
        expect(result.hasMoreRemaining, isTrue);
        expect(result.heldRoomCount, 3);
      },
    );

    test('satu batch tepat cap bukan selesai', () async {
      final result = await slate.executeManualUnreadableCleanup(
        cutoffUtc: t0,
        mayHaveMoreBeyondBatch: true,
        unreadableRefs: refs(2),
        isRoomHeld: (_) async => false,
        hideMessageStrict: (_, _) async {},
        deleteLocalByIds: (_) async {},
        clearUnreadableSummaryPreview: (_) async {},
      );
      expect(result.completed, isFalse);
      expect(result.hasMoreRemaining, isTrue);
    });
  });

  group('C29 mutasi reaksi v2 pra-gerbang cutoff ditahan', () {
    Message target() => Message(
      id: 'm-target',
      roomId: 'r1',
      senderId: 'u-me',
      content: 'halo',
      type: MessageType.text,
      createdAt: t0,
      updatedAt: t0,
    );

    test('pra-cutoff: nol mutasi, nol notifikasi', () async {
      final repo = ChatRepository(_FakeSupabaseService());
      final local = <String, Message>{'m-target': target()};
      var saves = 0;
      var notified = 0;
      repo
        ..resolveHistoryClearedMetaOverrideForTest = ((_) async =>
            (isKnown: true, historyClearedAt: t0.add(const Duration(hours: 1))))
        ..loadLocalMessageOverrideForTest = ((id) async => local[id])
        ..saveLocalMessageOverrideForTest = ((m) async {
          saves++;
          local[m.id] = m;
        })
        ..onIncomingV2ReactionApplied = ((_) => notified++);
      await repo.applyIncomingV2AppendOnlyControlEventForTest(
        roomId: 'r1',
        actorUserId: 'u-budi',
        controlMessageId: 'ctrl-pre',
        rawJson: V2AppendOnlyEnvelope.reaction(
          targetMessageId: 'm-target',
          emoji: '❤️',
          remove: false,
        ).encodeJson(),
      );
      expect(saves, 0);
      expect(local['m-target']!.reactions, isEmpty);
      expect(notified, 0);
    });

    test(
      'metadata unknown: ditahan pending, diterapkan sesudah dikenal',
      () async {
        final repo = ChatRepository(_FakeSupabaseService());
        final local = <String, Message>{'m-target': target()};
        final pending =
            <
              String,
              ({
                String controlMessageId,
                String roomId,
                String targetId,
                String actorUserId,
                String rawJson,
              })
            >{};
        var metaKnown = false;
        repo
          ..resolveHistoryClearedMetaOverrideForTest = ((_) async =>
              (isKnown: metaKnown, historyClearedAt: null))
          ..loadLocalMessageOverrideForTest = ((id) async => local[id])
          ..saveLocalMessageOverrideForTest = ((m) async => local[m.id] = m)
          ..savePendingV2ControlEventOverrideForTest =
              (({
                required String controlMessageId,
                required String roomId,
                required String targetId,
                required String actorUserId,
                required String rawJson,
              }) async {
                pending[controlMessageId] = (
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
          }) async => pending.values.toList())
          ..deletePendingV2ControlEventOverrideForTest = ((id) async {
            pending.remove(id);
          });
        await repo.applyIncomingV2AppendOnlyControlEventForTest(
          roomId: 'r1',
          actorUserId: 'u-budi',
          controlMessageId: 'ctrl-unknown',
          rawJson: V2AppendOnlyEnvelope.reaction(
            targetMessageId: 'm-target',
            emoji: '👍',
            remove: false,
          ).encodeJson(),
        );
        // Ditahan: belum mutasi, tetapi durable pending (tidak hilang).
        expect(local['m-target']!.reactions, isEmpty);
        expect(pending.keys, contains('ctrl-unknown'));

        metaKnown = true;
        await repo.applyDurablePendingV2ControlEventsForMessage(target());
        expect(local['m-target']!.reactions['👍'], contains('u-budi'));
        expect(pending, isEmpty);
      },
    );
  });
}
