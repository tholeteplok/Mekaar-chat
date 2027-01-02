import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/group_sender_key_models.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/models/room_participant_preferences.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/pending_key_outcome_classifier.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/chat/controllers/chat_screen_controller.dart';
import 'package:mekaar_chat/features/chat/providers/chat_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Slice D penutup R1–R10: C15 (eskalasi probe berbatas), C21 (pending di
/// luar 1000 pertama), C24 (controller terikat room aktif). Tes perilaku
/// nyata, bukan string-contains.
class _FakeSupabaseService extends Fake implements SupabaseService {
  @override
  String? get currentUserId => 'me';
}

class _MemoryChatRepo extends ChatRepository {
  _MemoryChatRepo() : super(_FakeSupabaseService());

  final List<({String roomId, String content})> sent = [];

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
    sent.add((roomId: roomId, content: content));
    final now = DateTime.now().toUtc();
    return Message(
      id: 'msg-${sent.length}',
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

  group('C15 eskalasi probe berbatas', () {
    test(
      'di batas + hook terminal absen: registry dipertahankan pada jeda '
      'plafon, plaintext terbukti berikutnya menghapus tanpa terminal',
      () async {
        final store = InMemorySenderKeyStore();
        final dist = _dist(store);
        final t0 = DateTime.utc(2027, 1, 2);
        await _seedPending(
          store,
          groupId: 'grp-d15a',
          lastStatus: 'probeInconclusive:7',
          at: t0,
        );
        await _saveState(store, 'grp-d15a');
        var probeResult = (
          recoveredCount: 0,
          unrecoverableCounterCount: 0,
          remainingFailedCount: 1,
          fetchFailed: false,
        );
        dist.pendingPlaintextProbe = ({
          required groupId,
          required senderId,
          required keyId,
        }) async => probeResult;

        // Probe ke-8 inconclusive, hook terminal absen: tidak dihapus,
        // tidak dijadwal 5 menit — jeda plafon + status menjelaskan.
        await dist.processDuePendingKeyRequests(currentUserId: 'me', now: t0);
        var pending = await _pending(store, t0);
        expect(pending, isNotNull);
        expect(pending!.lastStatus, 'probeInconclusive:8');
        expect(
          pending.nextRetryAtUtc,
          t0.add(PendingProbeEscalation.maxProbeDelay),
        );

        // Kesempatan plaintext tetap mendahului terminal pada due berikut.
        probeResult = (
          recoveredCount: 1,
          unrecoverableCounterCount: 0,
          remainingFailedCount: 0,
          fetchFailed: false,
        );
        await dist.processDuePendingKeyRequests(
          currentUserId: 'me',
          now: pending.nextRetryAtUtc,
        );
        expect(await _pending(store, t0), isNull);
      },
    );

    test('di batas + terminal unproven: dipertahankan berplafon; due '
        'berikut terminal terbukti menghapus', () async {
      final store = InMemorySenderKeyStore();
      final dist = _dist(store);
      final t0 = DateTime.utc(2027, 1, 2);
      await _seedPending(
        store,
        groupId: 'grp-d15b',
        lastStatus: 'probeInconclusive:7',
        at: t0,
      );
      await _saveState(store, 'grp-d15b');
      // Slice B: fetchFailed bukan eskalasi; bukti inconclusive nyata
      // adalah sisa gagal sesudah fetch berhasil.
      dist.pendingPlaintextProbe =
          ({required groupId, required senderId, required keyId}) async => (
            recoveredCount: 0,
            unrecoverableCounterCount: 0,
            remainingFailedCount: 1,
            fetchFailed: false,
          );
      var terminalCalls = 0;
      dist.onKeyUnavailableReceived =
          ({
            required groupId,
            required senderId,
            required requestedKeyId,
          }) async {
            terminalCalls++;
            throw const PendingTerminalMarkingUnprovenException(
              PendingKeyEvidence.noLocalCandidate,
            );
          };
      await dist.processDuePendingKeyRequests(currentUserId: 'me', now: t0);
      final pending = await _pending(store, t0);
      expect(terminalCalls, 1);
      expect(pending, isNotNull, reason: 'unproven tidak menghapus');
      expect(pending!.lastStatus, 'probeInconclusive:8');
      expect(
        pending.nextRetryAtUtc,
        t0.add(PendingProbeEscalation.maxProbeDelay),
      );

      dist.onKeyUnavailableReceived =
          ({
            required groupId,
            required senderId,
            required requestedKeyId,
          }) async {
            terminalCalls++;
          };
      await dist.processDuePendingKeyRequests(
        currentUserId: 'me',
        now: pending.nextRetryAtUtc,
      );
      expect(terminalCalls, 2);
      expect(await _pending(store, t0), isNull);
    });

    test('probe unavailable lama: jeda berplafon, hitungan terukur, '
        'tidak pernah terminal', () async {
      final store = InMemorySenderKeyStore();
      final dist = _dist(store);
      final t0 = DateTime.utc(2027, 1, 2);
      await _seedPending(
        store,
        groupId: 'grp-d15c',
        lastStatus: 'probeUnavailable:20',
        at: t0,
      );
      await _saveState(store, 'grp-d15c');
      var terminalCalls = 0;
      dist.onKeyUnavailableReceived =
          ({
            required groupId,
            required senderId,
            required requestedKeyId,
          }) async {
            terminalCalls++;
          };
      // pendingPlaintextProbe absen.
      await dist.processDuePendingKeyRequests(currentUserId: 'me', now: t0);
      final pending = await _pending(store, t0);
      expect(terminalCalls, 0, reason: 'plaintext belum pernah dicoba');
      expect(pending!.lastStatus, 'probeUnavailable:21');
      expect(
        pending.nextRetryAtUtc,
        t0.add(PendingProbeEscalation.maxProbeDelay),
      );
    });

    test('merge monoton mempertahankan eskalasi, attempt lebih tinggi '
        'non-eskalasi menang', () {
      final t0 = DateTime.utc(2027, 1, 2);
      PendingGroupKeyRequest entry({
        required int attempt,
        required String status,
      }) => PendingGroupKeyRequest(
        groupId: 'g',
        senderId: 'bob',
        keyId: 1,
        firstSeenAtUtc: t0,
        nextRetryAtUtc: t0.add(const Duration(hours: 1)),
        attemptCount: attempt,
        lastStatus: status,
      );
      final merged = mergePendingKeyRequest(
        entry(attempt: 0, status: 'probeInconclusive:5'),
        entry(attempt: 0, status: 'pending'),
      );
      expect(merged.lastStatus, 'probeInconclusive:5');
      final newCycle = mergePendingKeyRequest(
        entry(attempt: 0, status: 'probeInconclusive:5'),
        entry(attempt: 1, status: 'sent'),
      );
      expect(newCycle.lastStatus, 'sent');
      expect(newCycle.attemptCount, 1);
    });
  });

  group('C21 pending di luar 1000 pertama', () {
    test('1200 pesan lama sudah terbaca lokal, pending terakhir '
        'terjangkau dan pulih', () async {
      const aliceId = 'alice';
      final senderStore = InMemorySenderKeyStore();
      final receiverStore = InMemorySenderKeyStore();
      final sender = GroupE2eeService(store: senderStore);
      final receiver = GroupE2eeService(store: receiverStore);
      await sender.generateSenderKey('g-d21', keyId: 1);
      final record = await sender.getOrGenerateOurSenderKey('g-d21');
      await receiver.registerSenderKeyState(
        groupId: 'g-d21',
        senderId: aliceId,
        keyId: 1,
        chainKey: record.chainKey,
        signingPublicKeyBytes: record.signingPublicKeyBytes,
        counter: 0,
      );
      final repo = ChatRepository(SupabaseService());
      repo.groupE2eeServiceOverrideForTest = receiver;
      repo.loadLocalMessageOverrideForTest = (id) async {
        if (!id.startsWith('lama-')) return null;
        final ts = DateTime.utc(2027, 1, 2);
        return Message(
          id: id,
          roomId: 'g-d21',
          senderId: aliceId,
          content: 'sudah terbaca',
          type: MessageType.text,
          createdAt: ts,
          updatedAt: ts,
        );
      };
      final saved = <Message>[];
      repo.saveLocalMessageOverrideForTest = (msg) async => saved.add(msg);

      final t0 = DateTime.utc(2027, 1, 2);
      final remote = <Message>[
        for (var i = 0; i < 1200; i++)
          Message(
            id: 'lama-${i.toString().padLeft(4, '0')}',
            roomId: 'g-d21',
            senderId: aliceId,
            content: GroupMessageEnvelope(
              groupId: 'g-d21',
              senderId: aliceId,
              keyId: 1,
              counter: i,
              nonceB64: 'bm9uY2U=',
              ciphertextB64: 'Y2lwaGVy',
              signatureB64: 'c2ln',
            ).toJsonString(),
            type: MessageType.text,
            isEncrypted: true,
            createdAt: t0.add(Duration(seconds: i)),
            updatedAt: t0.add(Duration(seconds: i)),
          ),
      ];
      final env = await sender.encryptGroupMessage(
        groupId: 'g-d21',
        senderId: aliceId,
        plaintext: 'pending terakhir',
      );
      remote.add(
        Message(
          id: 'pending-terakhir',
          roomId: 'g-d21',
          senderId: aliceId,
          content: env.toJsonString(),
          type: MessageType.text,
          isEncrypted: true,
          createdAt: t0.add(const Duration(seconds: 1200)),
          updatedAt: t0.add(const Duration(seconds: 1200)),
        ),
      );

      final res = await repo.retryTargetedGroupMessages(
        roomId: 'g-d21',
        senderId: aliceId,
        keyId: 1,
        offPoolMessageFetcherForTest: ({
          required roomId,
          required senderId,
        }) async => remote.reversed.toList(),
      );
      expect(res.recoveredCount, 1);
      expect(res.remainingFailedCount, 0);
      expect(res.fetchFailed, isFalse);
      expect(saved, isNotEmpty);
      expect(
        saved.map((m) => m.id).toSet(),
        {'pending-terakhir'},
        reason: 'hanya pending terakhir yang dipersist ulang',
      );
      expect(saved.last.content, 'pending terakhir');
    });
  });

  group('C24 controller rebind room aktif', () {
    testWidgets('pengaturan/timer/burn/last-seen mengikuti room baru, '
        'load room lama terlambat dibuang', (tester) async {
      SharedPreferences.setMockInitialValues({
        'room_view_once_roomA': true,
        'room_view_once_roomB': false,
      });
      final repo = _FakeRoomRepo();
      late WidgetRef widgetRef;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [chatRepositoryProvider.overrideWithValue(repo)],
          child: Consumer(
            builder: (context, ref, _) {
              widgetRef = ref;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final focusNode = FocusNode();
      final lastSeen = ValueNotifier<DateTime?>(null);
      addTearDown(() {
        focusNode.dispose();
        lastSeen.dispose();
      });
      var otherUserId = 'userA';
      final controller = ChatScreenController(
        chatId: 'roomA',
        ref: widgetRef,
        composerFocusNode: focusNode,
        isKeyboardVisible: () => false,
        isMounted: () => true,
        otherLastSeenNotifier: lastSeen,
        getOtherUserId: () => otherUserId,
      );
      addTearDown(controller.dispose);
      controller.start();
      await tester.pump();
      await tester.pump();
      expect(controller.chatId, 'roomA');
      expect(controller.autoDeleteMinutes, 60);
      expect(controller.burnOnExit, isTrue);
      expect(controller.isViewOnce, isTrue);
      expect(controller.isMuted, isTrue);
      lastSeen.value = DateTime.utc(2027, 1, 2);

      otherUserId = 'userB';
      controller.rebindToRoom('roomB', effectiveOtherUserId: 'userB');
      // Reset sinkron: tidak ada tampilan room A di room B.
      expect(controller.chatId, 'roomB');
      expect(controller.autoDeleteMinutes, 0);
      expect(controller.burnOnExit, isFalse);
      expect(controller.isViewOnce, isFalse);
      expect(controller.isMuted, isFalse);
      expect(lastSeen.value, isNull);
      await tester.pump();
      await tester.pump();
      // Burn keluar room A, pengaturan room B termuat.
      expect(repo.burnRooms, ['roomA']);
      expect(controller.autoDeleteMinutes, 30);
      expect(controller.burnOnExit, isFalse);
      expect(controller.isViewOnce, isFalse);
      expect(controller.isMuted, isFalse);

      // Purge timer menarget room B, bukan A.
      repo.purgeRooms.clear();
      await tester.pump(const Duration(seconds: 11));
      expect(repo.purgeRooms, contains('roomB'));
      expect(repo.purgeRooms, isNot(contains('roomA')));

      // Last-seen lawan bicara room B.
      await controller.refreshOtherLastSeenNow(throttle: Duration.zero);
      expect(repo.lastSeenUsers.last, 'userB');
      expect(lastSeen.value, repo.lastSeenByUser['userB']);
    });

    testWidgets('load pengaturan room lama yang selesai sesudah rebind '
        'tidak menimpa room baru; wipe timer lama tidak menembak', (
      tester,
    ) async {
      final repo = _FakeRoomRepo()..gateRoomA = Completer<void>();
      late WidgetRef widgetRef;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [chatRepositoryProvider.overrideWithValue(repo)],
          child: Consumer(
            builder: (context, ref, _) {
              widgetRef = ref;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final focusNode = FocusNode();
      final lastSeen = ValueNotifier<DateTime?>(null);
      addTearDown(() {
        focusNode.dispose();
        lastSeen.dispose();
      });
      final controller = ChatScreenController(
        chatId: 'roomA',
        ref: widgetRef,
        composerFocusNode: focusNode,
        isKeyboardVisible: () => false,
        isMounted: () => true,
        otherLastSeenNotifier: lastSeen,
      );
      addTearDown(controller.dispose);
      controller.start();
      await tester.pump();
      controller.rebindToRoom('roomB');
      await tester.pump();
      await tester.pump();
      expect(controller.autoDeleteMinutes, 30);
      // Load room A selesai terlambat (60 menit + burn + wipe 5 detik).
      repo.gateRoomA!.complete();
      await tester.pump();
      await tester.pump();
      expect(controller.chatId, 'roomB');
      expect(controller.autoDeleteMinutes, 30, reason: 'bukan 60 room A');
      expect(controller.burnOnExit, isFalse);
      expect(controller.scheduledWipeMode, 'off');
      await tester.pump(const Duration(seconds: 6));
      expect(repo.wipeRooms, isEmpty, reason: 'wipe room A tidak menembak');
    });
  });
}

class _FakeRoomRepo extends Fake implements ChatRepository {
  Completer<void>? gateRoomA;
  final List<String> purgeRooms = [];
  final List<String> burnRooms = [];
  final List<String> wipeRooms = [];
  final List<String> lastSeenUsers = [];
  final Map<String, DateTime> lastSeenByUser = {
    'userA': DateTime.utc(2027, 1, 1),
    'userB': DateTime.utc(2027, 1, 2),
  };

  @override
  Future<
    ({
      int disappearingMinutes,
      bool burnOnExit,
      Map<String, dynamic>? scheduledWipe,
    })
  >
  getRoomPrivacySettings(String roomId) async {
    if (roomId == 'roomA') {
      if (gateRoomA != null) await gateRoomA!.future;
      return (
        disappearingMinutes: 60,
        burnOnExit: true,
        scheduledWipe: {
          'scheduled_wipe_mode': 'one_shot',
          'scheduled_wipe_target_at': DateTime.now()
              .toUtc()
              .add(const Duration(seconds: 5))
              .toIso8601String(),
        },
      );
    }
    return (disappearingMinutes: 30, burnOnExit: false, scheduledWipe: null);
  }

  @override
  Future<RoomParticipantPreferences?> getRoomPreferences(String roomId) async =>
      RoomParticipantPreferences(roomId: roomId, isMuted: roomId == 'roomA');

  @override
  Future<int> purgeExpiredMessages({String? targetRoomId}) async {
    if (targetRoomId != null) purgeRooms.add(targetRoomId);
    return 0;
  }

  @override
  Future<RoomDeletionOutcome> executeRoomBurnOnExit(
    String roomId, {
    Future<void> Function(String roomId)? rpcOverride,
  }) async {
    burnRooms.add(roomId);
    return RoomDeletionOutcome.completed;
  }

  @override
  Future<({RoomDeletionOutcome outcome, int deletedCount})>
  executeRoomScheduledWipe(
    String roomId, {
    String? mode,
    String? timeString,
    DateTime? targetAtUtc,
    Future<int> Function(String roomId)? rpcOverride,
  }) async {
    wipeRooms.add(roomId);
    return (outcome: RoomDeletionOutcome.completed, deletedCount: 0);
  }

  @override
  Future<void> updateLastSeen() async {}

  @override
  Future<DateTime?> getLastSeen(String userId) async {
    lastSeenUsers.add(userId);
    return lastSeenByUser[userId];
  }
}
