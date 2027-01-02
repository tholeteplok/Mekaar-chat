import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/providers/time_tick_provider.dart';
import 'package:mekaar_chat/data/models/chat_theme_model.dart';
import 'package:mekaar_chat/data/models/group_sender_key_models.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/models/room_participant_preferences.dart';
import 'package:mekaar_chat/data/models/user_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/call_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/repositories/forwarding_protection_repository.dart';
import 'package:mekaar_chat/data/repositories/screen_protection_repository.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/pending_key_outcome_classifier.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/providers/forwarding_protection_provider.dart';
import 'package:mekaar_chat/features/chat/providers/screen_protection_provider.dart';
import 'package:mekaar_chat/features/chat/screens/chat_screen.dart';
import 'package:mekaar_chat/features/settings/providers/chat_theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthState;

/// Slice B penutup R1–R10: C15 fetchFailed bukan eskalasi terminal,
/// C21 paginasi keyset pending (hapus di tengah pemindaian + jalur
/// produksi retry), C24 State reuse tidak bocor peserta/pin/banner/
/// pending room lama. Tes adversarial perilaku, bukan string-contains
/// (kecuali filter PostgREST produksi yang memang string kontrak).
class _FakeSupabaseService extends Fake implements SupabaseService {
  @override
  String? get currentUserId => 'me';
}

class _MemoryChatRepo extends ChatRepository {
  _MemoryChatRepo() : super(_FakeSupabaseService());
  @override
  Future<Message> sendMessage(
    String roomId,
    String content, {
    String? mediaUrl,
    MessageType type = MessageType.text,
    bool isViewOnce = false,
    String? replyToId,
    DateTime? autoDeleteAt,
    bool isGroup = false,
    bool isForwarded = false,
  }) async {
    final now = DateTime.now().toUtc();
    return Message(
      id: 'msg-1',
      roomId: roomId,
      senderId: 'me',
      content: content,
      type: type,
      createdAt: now,
      updatedAt: now,
      isEncrypted: true,
    );
  }

  @override
  Future<String> createRoom(
    String otherUserId,
    String type, {
    bool screenshotProtectionEnabled = true,
  }) async => 'dm-$otherUserId';
}

GroupKeyDistributionService _dist(InMemorySenderKeyStore store) {
  return GroupKeyDistributionService(
      senderKeyStore: store,
      groupE2eeService: GroupE2eeService(store: store),
      chatRepository: _MemoryChatRepo(),
      membershipVerifier: (_, _, _) async => true,
    )
    ..identityKeyPublisherOverrideForTest = ((_, _) async => true)
    ..pendingRetrySessionGuard = ((_) => true)
    ..guestCloakGuard = ((_, _) => false);
}

Future<void> _saveState(InMemorySenderKeyStore store, String groupId) {
  return store.saveSenderState(
    SenderKeyState(
      groupId: groupId,
      senderId: 'bob',
      keyId: 1,
      chainKey: List<int>.filled(32, 1),
      signingPublicKeyBytes: List<int>.filled(32, 2),
      counter: 0,
      updatedAt: DateTime.utc(2027, 1, 2),
    ),
  );
}

Future<PendingGroupKeyRequest?> _pending(
  InMemorySenderKeyStore store,
  DateTime now,
) async {
  final due = await store.getDuePendingKeyRequests(
    now: now.add(const Duration(days: 365)),
  );
  return due.isEmpty ? null : due.single;
}

Future<void> _seedPending(
  InMemorySenderKeyStore store, {
  required String groupId,
  required String lastStatus,
  required DateTime at,
}) {
  return store.upsertPendingKeyRequest(
    PendingGroupKeyRequest(
      groupId: groupId,
      senderId: 'bob',
      keyId: 1,
      firstSeenAtUtc: at,
      nextRetryAtUtc: at,
      lastStatus: lastStatus,
    ),
  );
}

Message _stub(String id, DateTime at, {String roomId = 'g-b21'}) => Message(
  id: id,
  roomId: roomId,
  senderId: 'alice',
  content: '',
  type: MessageType.text,
  isEncrypted: true,
  createdAt: at,
  updatedAt: at,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await NewDeviceCleanSlateService.instance.writeDecision(
      userId: 'me',
      decision: CleanSlateDecision.notNeeded,
    );
  });

  group('C15 fetchFailed bukan eskalasi terminal', () {
    test('classifier: fetchFailed bukti terpisah transient untuk semua '
        'kombinasi hitungan', () {
      for (final r in <PendingPlaintextProbeResult>[
        (
          recoveredCount: 0,
          unrecoverableCounterCount: 0,
          remainingFailedCount: 0,
          fetchFailed: true,
        ),
        (
          recoveredCount: 0,
          unrecoverableCounterCount: 0,
          remainingFailedCount: 3,
          fetchFailed: true,
        ),
        (
          recoveredCount: 1,
          unrecoverableCounterCount: 0,
          remainingFailedCount: 0,
          fetchFailed: true,
        ),
        (
          recoveredCount: 0,
          unrecoverableCounterCount: 1,
          remainingFailedCount: 0,
          fetchFailed: true,
        ),
      ]) {
        final evidence = PendingKeyOutcomeClassifier.evidenceForDecryptProbe(
          r,
        );
        expect(
          evidence,
          PendingKeyEvidence.decryptProbeFetchFailed,
          reason: '$r',
        );
        final decision = PendingKeyOutcomeClassifier.decide(evidence);
        expect(decision.mayDeletePending, isFalse);
        expect(decision.mayMarkTerminal, isFalse);
        expect(decision.mayCountAttemptTowardTerminal, isFalse);
        expect(decision.maySendRequest, isFalse);
        expect(decision.isTransient, isTrue);
      }
      // Tanpa fetchFailed, sisa gagal tetap inconclusive yang terhitung.
      expect(
        PendingKeyOutcomeClassifier.evidenceForDecryptProbe((
          recoveredCount: 0,
          unrecoverableCounterCount: 0,
          remainingFailedCount: 1,
          fetchFailed: false,
        )),
        PendingKeyEvidence.decryptProbeInconclusive,
      );
    });

    test('status komposit: hitungan inconclusive lama dipertahankan '
        'melewati fetchFailed/unavailable, merge monoton mengenalnya', () {
      expect(
        PendingProbeEscalation.inconclusiveCount('probeFetchFailed:4:7'),
        7,
      );
      expect(PendingProbeEscalation.fetchFailedCount('probeFetchFailed:4:7'), 4);
      expect(
        PendingProbeEscalation.inconclusiveCount('probeUnavailable:2:5'),
        5,
      );
      expect(PendingProbeEscalation.isEscalationStatus('probeFetchFailed:1:0'),
          isTrue);
      final t0 = DateTime.utc(2027, 1, 2);
      PendingGroupKeyRequest entry(String status) => PendingGroupKeyRequest(
        groupId: 'g',
        senderId: 'bob',
        keyId: 1,
        firstSeenAtUtc: t0,
        nextRetryAtUtc: t0,
        lastStatus: status,
      );
      final merged = mergePendingKeyRequest(
        entry('probeFetchFailed:3:7'),
        entry('pending'),
      );
      expect(merged.lastStatus, 'probeFetchFailed:3:7');
    });

    test('runner: 10 probe offline di ambang 7 tidak terminal, hitungan '
        'inconclusive utuh, probe nyata berikutnya terminal sekali',
        () async {
      final store = InMemorySenderKeyStore();
      final dist = _dist(store);
      final t0 = DateTime.utc(2027, 1, 2);
      await _seedPending(
        store,
        groupId: 'grp-b15a',
        lastStatus: 'probeInconclusive:7',
        at: t0,
      );
      await _saveState(store, 'grp-b15a');
      var terminalCalls = 0;
      dist.onKeyUnavailableReceived =
          ({
            required groupId,
            required senderId,
            required requestedKeyId,
          }) async {
            terminalCalls++;
          };
      var fetchFailed = true;
      dist.pendingPlaintextProbe =
          ({required groupId, required senderId, required keyId}) async => (
            recoveredCount: 0,
            unrecoverableCounterCount: 0,
            remainingFailedCount: 1,
            fetchFailed: fetchFailed,
          );

      var now = t0;
      for (var i = 1; i <= 10; i++) {
        await dist.processDuePendingKeyRequests(
          currentUserId: 'me',
          now: now,
        );
        final pending = await _pending(store, t0);
        expect(pending, isNotNull, reason: 'offline ke-$i bukan terminal');
        expect(pending!.attemptCount, 0);
        expect(pending.lastStatus, 'probeFetchFailed:$i:7');
        expect(terminalCalls, 0, reason: 'offline ke-$i');
        now = pending.nextRetryAtUtc;
      }
      // Bukti dekripsi gagal nyata (fetch berhasil): 7+1 mencapai batas.
      fetchFailed = false;
      await dist.processDuePendingKeyRequests(currentUserId: 'me', now: now);
      expect(terminalCalls, 1);
      expect(await _pending(store, t0), isNull);
    });

    test('runner: selang-seling fetchFailed tidak menaikkan maupun '
        'mereset hitungan inconclusive', () async {
      final store = InMemorySenderKeyStore();
      final dist = _dist(store);
      final t0 = DateTime.utc(2027, 1, 2);
      await _seedPending(
        store,
        groupId: 'grp-b15b',
        lastStatus: 'pending',
        at: t0,
      );
      await _saveState(store, 'grp-b15b');
      var terminalCalls = 0;
      dist.onKeyUnavailableReceived =
          ({
            required groupId,
            required senderId,
            required requestedKeyId,
          }) async {
            terminalCalls++;
          };
      final results = <bool>[true, false, true, true, false];
      var idx = 0;
      dist.pendingPlaintextProbe =
          ({required groupId, required senderId, required keyId}) async => (
            recoveredCount: 0,
            unrecoverableCounterCount: 0,
            remainingFailedCount: 1,
            fetchFailed: results[idx++],
          );
      var now = t0;
      final expected = [
        'probeFetchFailed:1:0',
        'probeInconclusive:1',
        'probeFetchFailed:1:1',
        'probeFetchFailed:2:1',
        'probeInconclusive:2',
      ];
      for (final status in expected) {
        await dist.processDuePendingKeyRequests(
          currentUserId: 'me',
          now: now,
        );
        final pending = await _pending(store, t0);
        expect(pending!.lastStatus, status);
        now = pending.nextRetryAtUtc;
      }
      expect(terminalCalls, 0);
    });
  });

  group('C21 paginasi keyset pending', () {
    test('filter PostgREST produksi adalah keyset (created_at,id) gt', () {
      final at = DateTime.utc(2027, 1, 2, 3, 4, 5);
      expect(
        ChatRepository.targetedStubCursorOrFilter(at, 'msg-9'),
        'created_at.gt.2027-01-02T03:04:05.000Z,'
        'and(created_at.eq.2027-01-02T03:04:05.000Z,id.gt.msg-9)',
      );
    });

    test('hapus+sisip di tengah pemindaian tidak melompati pending, '
        'timestamp sama tie-break id, tanpa duplikat', () async {
      final t0 = DateTime.utc(2027, 1, 2);
      // 250 stub, timestamp berkelompok 10 per detik (tie-break id).
      final server = <Message>[
        for (var i = 0; i < 250; i++)
          _stub(
            'm-${i.toString().padLeft(4, '0')}',
            t0.add(Duration(seconds: i ~/ 10)),
          ),
      ];
      var pageCalls = 0;
      final fetched = await ChatRepository.fetchTargetedGroupStubsKeyset(
        pageSize: 100,
        fetchPage:
            ({afterCreatedAtUtc, afterId, required limit}) async {
              pageCalls++;
              final sorted = List<Message>.of(server)
                ..sort((a, b) {
                  final ts = a.createdAt.compareTo(b.createdAt);
                  return ts != 0 ? ts : a.id.compareTo(b.id);
                });
              final page = sorted
                  .where(
                    (m) =>
                        afterCreatedAtUtc == null ||
                        m.createdAt.isAfter(afterCreatedAtUtc) ||
                        (m.createdAt.isAtSameMomentAs(afterCreatedAtUtc) &&
                            m.id.compareTo(afterId!) > 0),
                  )
                  .take(limit)
                  .toList();
              if (pageCalls == 1) {
                // Hapus 50 baris yang sudah terbaca + sisip 10 baris
                // sebelum kursor: offset akan melompati 40 baris berikut.
                server.removeWhere(
                  (m) => page.take(50).any((p) => p.id == m.id),
                );
                server.addAll([
                  for (var i = 0; i < 10; i++)
                    _stub('sisip-$i', t0.subtract(Duration(seconds: i + 1))),
                ]);
              }
              return page;
            },
      );
      final ids = fetched.map((m) => m.id).toList();
      expect(ids.toSet().length, ids.length, reason: 'tanpa duplikat');
      expect(ids, contains('m-0100'), reason: 'baris sesudah halaman 1');
      expect(ids, contains('m-0249'), reason: 'pending terakhir');
      expect(ids.length, 250);
    });

    test('kelipatan persis pageSize berhenti; halaman tak maju = error '
        'jujur berbatas, bukan loop selamanya', () async {
      final t0 = DateTime.utc(2027, 1, 2);
      final all = [
        for (var i = 0; i < 200; i++)
          _stub('m-${i.toString().padLeft(4, '0')}', t0.add(Duration(seconds: i))),
      ];
      var calls = 0;
      final fetched = await ChatRepository.fetchTargetedGroupStubsKeyset(
        pageSize: 100,
        fetchPage: ({afterCreatedAtUtc, afterId, required limit}) async {
          calls++;
          return all
              .where(
                (m) =>
                    afterCreatedAtUtc == null ||
                    m.createdAt.isAfter(afterCreatedAtUtc),
              )
              .take(limit)
              .toList();
        },
      );
      expect(fetched.length, 200);
      expect(calls, 3, reason: 'halaman kosong terakhir membuktikan habis');

      var stuckCalls = 0;
      await expectLater(
        ChatRepository.fetchTargetedGroupStubsKeyset(
          pageSize: 2,
          fetchPage: ({afterCreatedAtUtc, afterId, required limit}) async {
            stuckCalls++;
            return [_stub('a', t0), _stub('b', t0)];
          },
        ),
        throwsStateError,
      );
      expect(stuckCalls, lessThanOrEqualTo(3));
    });

    test('jalur produksi retry: transport per-halaman keyset + hapus di '
        'tengah, pending terakhir pulih (bukan fetcher sekali-jalan)',
        () async {
      const aliceId = 'alice';
      final senderStore = InMemorySenderKeyStore();
      final receiverStore = InMemorySenderKeyStore();
      final sender = GroupE2eeService(store: senderStore);
      final receiver = GroupE2eeService(store: receiverStore);
      await sender.generateSenderKey('g-b21', keyId: 1);
      final record = await sender.getOrGenerateOurSenderKey('g-b21');
      await receiver.registerSenderKeyState(
        groupId: 'g-b21',
        senderId: aliceId,
        keyId: 1,
        chainKey: record.chainKey,
        signingPublicKeyBytes: record.signingPublicKeyBytes,
        counter: 0,
      );
      final env = await sender.encryptGroupMessage(
        groupId: 'g-b21',
        senderId: aliceId,
        plaintext: 'pending sesudah hapus',
      );
      final t0 = DateTime.utc(2027, 1, 2);
      final server = <Message>[
        for (var i = 0; i < 230; i++)
          _stub(
            'lama-${i.toString().padLeft(4, '0')}',
            t0.add(Duration(seconds: i)),
          ),
        _stub('pending-akhir', t0.add(const Duration(seconds: 230))),
      ];
      final repo = ChatRepository(SupabaseService());
      repo.groupE2eeServiceOverrideForTest = receiver;
      repo.loadLocalMessageOverrideForTest = (id) async {
        if (!id.startsWith('lama-')) return null;
        return Message(
          id: id,
          roomId: 'g-b21',
          senderId: aliceId,
          content: 'sudah terbaca',
          type: MessageType.text,
          createdAt: t0,
          updatedAt: t0,
        );
      };
      final saved = <Message>[];
      repo.saveLocalMessageOverrideForTest = (msg) async => saved.add(msg);
      var pageCalls = 0;
      final cursors = <String?>[];
      repo.targetedStubPageFetcherForTest =
          ({
            required roomId,
            required senderId,
            afterCreatedAtUtc,
            afterId,
            required limit,
          }) async {
            pageCalls++;
            cursors.add(afterId);
            final sorted = List<Message>.of(server)
              ..sort((a, b) {
                final ts = a.createdAt.compareTo(b.createdAt);
                return ts != 0 ? ts : a.id.compareTo(b.id);
              });
            final page = sorted
                .where(
                  (m) =>
                      afterCreatedAtUtc == null ||
                      m.createdAt.isAfter(afterCreatedAtUtc) ||
                      (m.createdAt.isAtSameMomentAs(afterCreatedAtUtc) &&
                          m.id.compareTo(afterId!) > 0),
                )
                .take(limit)
                .toList();
            if (pageCalls == 1) {
              // Hapus separuh halaman pertama sesudah terbaca.
              final gone = page.take(50).map((m) => m.id).toSet();
              server.removeWhere((m) => gone.contains(m.id));
            }
            return page;
          };

      final res = await repo.retryTargetedGroupMessages(
        roomId: 'g-b21',
        senderId: aliceId,
        keyId: 1,
        rawEnvelopeFetcherForTest: (ids) async => {
          for (final id in ids)
            if (id == 'pending-akhir') id: env.toJsonString(),
        },
      );
      expect(pageCalls, greaterThanOrEqualTo(3));
      expect(cursors.first, isNull);
      expect(cursors[1], 'lama-0099', reason: 'kursor keyset, bukan offset');
      expect(res.fetchFailed, isFalse);
      expect(res.recoveredCount, 1);
      expect(saved.map((m) => m.id), ['pending-akhir']);
      expect(saved.single.content, 'pending sesudah hapus');
    });
  });

  group('C24 State reuse room lain', () {
    testWidgets('peserta/pin/announcement room lama tidak tampil di room '
        'baru selagi detail baru belum tiba, lalu detail baru menang',
        (tester) async {
      final harness = _Harness();
      harness.repo.detailsByRoom[_Harness.roomA] = Future.value(
        _groupDetails(
          name: 'Grup A',
          announcementOnly: true,
          myRole: 'member',
          pinnedId: 'pin-a',
          participants: [('alice-a', 'AliceA')],
        ),
      );
      final gateB = Completer<Map<String, dynamic>?>();
      harness.repo.detailsByRoom[_Harness.roomB] = gateB.future;
      await tester.pumpWidget(
        harness.build(
          const ChatScreen(
            chatId: _Harness.roomA,
            chatName: 'Grup A',
            chatAvatar: 'A',
            isGroup: true,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('AliceA'), findsWidgets);
      expect(
        find.text('Hanya admin yang dapat mengirim pesan di grup ini.'),
        findsOneWidget,
      );

      await tester.pumpWidget(
        harness.build(
          const ChatScreen(
            chatId: _Harness.roomB,
            chatName: 'Grup B',
            chatAvatar: 'B',
            isGroup: true,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        find.textContaining('AliceA'),
        findsNothing,
        reason: 'peserta/banner room lama bocor ke room baru',
      );
      expect(
        find.text('Hanya admin yang dapat mengirim pesan di grup ini.'),
        findsNothing,
        reason: 'announcement/role room lama bocor',
      );
      expect(
        find.textContaining('pesan disematkan'),
        findsNothing,
        reason: 'pin room lama bocor',
      );
      expect(find.textContaining('HaloB'), findsWidgets);

      gateB.complete(
        _groupDetails(
          name: 'Grup B',
          announcementOnly: false,
          myRole: 'owner',
          pinnedId: null,
          participants: [('bob-b', 'BobB')],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('AliceA'), findsNothing);
      expect(find.textContaining('HaloB'), findsWidgets);
      await tester.pumpWidget(harness.build(const SizedBox()));
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
    });

    testWidgets('detail room lama yang tiba terlambat tidak menimpa '
        'room baru', (tester) async {
      final harness = _Harness();
      final gateA = Completer<Map<String, dynamic>?>();
      harness.repo.detailsByRoom[_Harness.roomA] = gateA.future;
      harness.repo.detailsByRoom[_Harness.roomB] = Future.value(
        _groupDetails(
          name: 'Grup B',
          announcementOnly: false,
          myRole: 'owner',
          pinnedId: null,
          participants: [('bob-b', 'BobB')],
        ),
      );
      await tester.pumpWidget(
        harness.build(
          const ChatScreen(
            chatId: _Harness.roomA,
            chatName: 'Grup A',
            chatAvatar: 'A',
            isGroup: true,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpWidget(
        harness.build(
          const ChatScreen(
            chatId: _Harness.roomB,
            chatName: 'Grup B',
            chatAvatar: 'B',
            isGroup: true,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('HaloB'), findsWidgets);

      gateA.complete(
        _groupDetails(
          name: 'Grup A',
          announcementOnly: true,
          myRole: 'member',
          pinnedId: 'pin-a',
          participants: [('alice-a', 'AliceA')],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        find.textContaining('AliceA'),
        findsNothing,
        reason: 'async peserta room lama menimpa room baru',
      );
      expect(
        find.text('Hanya admin yang dapat mengirim pesan di grup ini.'),
        findsNothing,
      );
      expect(find.textContaining('pesan disematkan'), findsNothing);
      expect(find.textContaining('Grup B'), findsWidgets);
      await tester.pumpWidget(harness.build(const SizedBox()));
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
    });
  });
}

Map<String, dynamic> _groupDetails({
  required String name,
  required bool announcementOnly,
  required String myRole,
  required String? pinnedId,
  required List<(String, String)> participants,
}) {
  return {
    'room': {
      'name': name,
      'avatar_url': null,
      'is_announcement_only': announcementOnly,
      'pinned_message_id': pinnedId,
      'pinned_message_created_at': pinnedId == null
          ? null
          : DateTime.utc(2027, 1, 2).toIso8601String(),
    },
    'participants': [
      {
        'profile_id': 'user_me',
        'role': myRole,
        'history_cleared_at': null,
        'public_profiles': {
          'username': 'me',
          'full_name': 'Me',
          'display_name': 'Me',
          'avatar_url': null,
        },
      },
      for (final (id, display) in participants)
        {
          'profile_id': id,
          'role': 'member',
          'history_cleared_at': null,
          'public_profiles': {
            'username': id,
            'full_name': display,
            'display_name': display,
            'avatar_url': null,
          },
        },
    ],
  };
}

class _FakeAuthRepository extends Fake implements AuthRepository {}

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier() : super(_FakeAuthRepository()) {
    state = AuthState(
      user: User(
        id: 'user_me',
        appMetadata: const {},
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: DateTime.utc(2026).toIso8601String(),
      ),
      profile: Profile(
        id: 'user_me',
        username: 'pengguna_test',
        fullName: 'Pengguna Test',
        displayName: 'Pengguna',
        email: 'test@example.com',
        pinHash: 'x',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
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

class _RecordingActions extends Fake implements ChatActionsNotifier {
  @override
  Future<void> hideMessageForMe(String messageId, {String? roomId}) async {}
  @override
  Future<void> markRoomRead(String roomId, {bool publishReceipt = true}) async {}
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
  final Map<String, Future<Map<String, dynamic>?>> detailsByRoom = {};
  @override
  Future<int> getRoomEncryptionVersion(String roomId) async => 0;
  @override
  Future<int> getRoomEncryptionVersionFresh(
    String roomId, {
    bool forceRefresh = true,
    bool failClosed = false,
  }) async => 0;
  @override
  Future<List<Map<String, dynamic>>> getRooms({
    void Function(List<Map<String, dynamic>>)? onInitialInboxReady,
  }) async => [];
  @override
  Future<List<Map<String, dynamic>>> getCachedRooms() async => [];
  @override
  Future<int> getRoomDisappearingHours(String roomId) async => 0;
  @override
  Future<int> getRoomDisappearingMinutes(String roomId) async => 0;
  @override
  Future<void> updateRoomDisappearingDuration(
    String roomId,
    int minutes,
  ) async {}
  @override
  Future<bool> getRoomBurnOnExit(String roomId) async => false;
  @override
  Future<RoomDeletionOutcome> executeRoomBurnOnExit(
    String roomId, {
    Future<void> Function(String roomId)? rpcOverride,
  }) async => RoomDeletionOutcome.completed;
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
  }) => true;
  @override
  bool canEditMessage(
    Message message, {
    required bool isGuardianRoom,
    DateTime? now,
  }) => true;
  @override
  String? getEditRestrictionReason(
    Message message, {
    required bool isGuardianRoom,
    DateTime? now,
  }) => null;
  @override
  Future<Map<String, dynamic>?> getGroupDetails(String roomId) =>
      detailsByRoom[roomId] ?? Future.value(null);
  @override
  Future<RoomParticipantPreferences?> getRoomPreferences(
    String roomId,
  ) async => null;
  @override
  Future<Map<String, dynamic>?> searchProfileById(String userId) async => null;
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

class _Harness {
  static const roomA = 'room_slice_b_a';
  static const roomB = 'room_slice_b_b';
  final repo = _FakeChatRepository();
  final autoLock = AutoLockController();
  final actions = _RecordingActions();
  final auth = _FakeAuthNotifier();
  late final ProviderContainer container = ProviderContainer(
    overrides: [
      authProvider.overrideWith((ref) => auth),
      autoLockControllerProvider.overrideWithValue(autoLock),
      chatActionsProvider.overrideWithValue(actions),
      chatRoomsProvider.overrideWith((ref) => _FakeChatRoomsNotifier()),
      callRepositoryProvider.overrideWithValue(_FakeCallRepository()),
      chatRepositoryProvider.overrideWithValue(repo),
      for (final roomId in [roomA, roomB]) ...[
        chatMessagesProvider(roomId).overrideWith(
          (ref) => Stream.value([
            if (roomId == roomA)
              Message(
                id: 'pin-a',
                roomId: roomId,
                senderId: 'alice-a',
                content: 'PinA',
                type: MessageType.text,
                createdAt: DateTime.now().toUtc(),
                updatedAt: DateTime.now().toUtc(),
              )
            else
              Message(
                id: 'msg-b',
                roomId: roomId,
                senderId: 'alice-a',
                content: 'HaloB',
                type: MessageType.text,
                createdAt: DateTime.now().toUtc(),
                updatedAt: DateTime.now().toUtc(),
              ),
          ]),
        ),
        roomScreenProtectionProvider(roomId).overrideWith(
          (ref) => Stream.value(const RoomScreenProtection.failClosed()),
        ),
        roomForwardingProtectionProvider(roomId).overrideWith(
          (ref) => Stream.value(const RoomForwardingProtection.failClosed()),
        ),
        e2eeRoomStatusProvider(
          roomId,
        ).overrideWith((ref) => _FakeE2eeRoomStatusNotifier(roomId)),
      ],
      chatThemeProvider.overrideWith((ref) => _FakeChatThemeNotifier()),
      timeTickProvider.overrideWith((ref) => Stream.value(DateTime.now())),
    ],
  );

  Widget build(Widget child) {
    return UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: child),
    );
  }
}
