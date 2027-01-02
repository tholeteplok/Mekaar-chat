import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/group_sender_key_models.dart';
import 'package:mekaar_chat/data/models/group_skdm_models.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/pending_key_outcome_classifier.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

GroupKeyDistributionService _dist({
  required InMemorySenderKeyStore store,
  required _MemoryChatRepo repo,
}) {
  return GroupKeyDistributionService(
    senderKeyStore: store,
    groupE2eeService: GroupE2eeService(store: store),
    chatRepository: repo,
    membershipVerifier: (_, _, _) async => true,
  )..identityKeyPublisherOverrideForTest = ((_, _) async => true);
}

Future<void> _saveState(
  InMemorySenderKeyStore store, {
  required String groupId,
  required int keyId,
  required DateTime at,
}) {
  return store.saveSenderState(
    SenderKeyState(
      groupId: groupId,
      senderId: 'bob',
      keyId: keyId,
      chainKey: List<int>.filled(32, 1),
      signingPublicKeyBytes: List<int>.filled(32, 2),
      counter: 0,
      updatedAt: at,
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

  group('classifier transient-vs-terminal bersama', () {
    test('bukti tak dikenal/absen tidak pernah terminal/hapus/hitung', () {
      for (final evidence in [
        PendingKeyEvidence.stateInstalledOnly,
        PendingKeyEvidence.decryptProbeInconclusive,
        PendingKeyEvidence.decryptProbeFetchFailed,
        PendingKeyEvidence.terminalHookAbsent,
        PendingKeyEvidence.guardAbsent,
        PendingKeyEvidence.guardCloaked,
        PendingKeyEvidence.noLocalCandidate,
        PendingKeyEvidence.rawEnvelopeMissing,
        PendingKeyEvidence.rawEnvelopeUnparseable,
        PendingKeyEvidence.unknownError,
      ]) {
        final decision = PendingKeyOutcomeClassifier.decide(evidence);
        expect(decision.mayDeletePending, isFalse, reason: evidence.name);
        expect(decision.mayMarkTerminal, isFalse, reason: evidence.name);
        expect(
          decision.mayCountAttemptTowardTerminal,
          isFalse,
          reason: evidence.name,
        );
        expect(decision.maySendRequest, isFalse, reason: evidence.name);
        expect(decision.isTransient, isTrue, reason: evidence.name);
      }
      expect(
        PendingKeyOutcomeClassifier.decide(PendingKeyEvidence.plaintextProven)
            .mayDeletePending,
        isTrue,
      );
      expect(
        PendingKeyOutcomeClassifier.decide(
          PendingKeyEvidence.terminalMarkingProven,
        ).mayDeletePending,
        isTrue,
      );
    });

    test(
      'probe dekripsi: sisa gagal/nol kandidat inconclusive, fetch gagal transient terpisah',
      () {
        PendingKeyEvidence evidenceOf(PendingPlaintextProbeResult r) =>
            PendingKeyOutcomeClassifier.evidenceForDecryptProbe(r);
        expect(
          evidenceOf((
            recoveredCount: 1,
            unrecoverableCounterCount: 0,
            remainingFailedCount: 1,
            fetchFailed: false,
          )),
          PendingKeyEvidence.decryptProbeInconclusive,
        );
        expect(
          evidenceOf((
            recoveredCount: 1,
            unrecoverableCounterCount: 0,
            remainingFailedCount: 0,
            fetchFailed: true,
          )),
          PendingKeyEvidence.decryptProbeFetchFailed,
        );
        expect(
          evidenceOf((
            recoveredCount: 0,
            unrecoverableCounterCount: 0,
            remainingFailedCount: 0,
            fetchFailed: false,
          )),
          PendingKeyEvidence.decryptProbeInconclusive,
        );
        expect(
          evidenceOf((
            recoveredCount: 2,
            unrecoverableCounterCount: 1,
            remainingFailedCount: 0,
            fetchFailed: false,
          )),
          PendingKeyEvidence.plaintextProven,
        );
        expect(
          evidenceOf((
            recoveredCount: 0,
            unrecoverableCounterCount: 1,
            remainingFailedCount: 0,
            fetchFailed: false,
          )),
          PendingKeyEvidence.terminalMarkingProven,
        );
      },
    );
  });

  group('C15 runner pending', () {
    test('state terpasang + probe inconclusive berulang: eskalasi terukur '
        'berbatas, terminal jujur sesudah batas, tanpa request', () async {
      final store = InMemorySenderKeyStore();
      final repo = _MemoryChatRepo();
      final dist = _dist(store: store, repo: repo)
        ..pendingRetrySessionGuard = ((_) => true)
        ..guestCloakGuard = ((_, _) => false);
      var terminalCalls = 0;
      dist.onKeyUnavailableReceived =
          ({
            required String groupId,
            required String senderId,
            required int requestedKeyId,
          }) async {
            terminalCalls++;
          };
      var probeCalls = 0;
      dist.pendingPlaintextProbe =
          ({
            required String groupId,
            required String senderId,
            required int keyId,
          }) async {
            probeCalls++;
            return (
              recoveredCount: 0,
              unrecoverableCounterCount: 0,
              remainingFailedCount: 1,
              fetchFailed: false,
            );
          };
      final t0 = DateTime.utc(2027, 1, 2);
      await dist.registerPendingKeyRequest(
        groupId: 'grp-c15a',
        senderId: 'bob',
        keyId: 1,
        now: t0,
      );
      await _saveState(store, groupId: 'grp-c15a', keyId: 1, at: t0);

      // Probe mengikuti jadwal jeda naik (5,10,20,... menit): sebelum
      // batas tidak terminal, attempt request tidak naik, tidak request.
      var now = t0;
      const maxProbes = PendingProbeEscalation.maxProbeInconclusiveAttempts;
      for (var i = 1; i < maxProbes; i++) {
        await dist.processDuePendingKeyRequests(
          currentUserId: 'me',
          now: now,
        );
        final pending = await _pending(store, t0);
        expect(pending, isNotNull, reason: 'probe ke-$i belum terminal');
        expect(pending!.attemptCount, 0);
        expect(pending.lastStatus, 'probeInconclusive:$i');
        expect(
          pending.nextRetryAtUtc,
          now.add(PendingProbeEscalation.delayForCount(i)),
          reason: 'jeda probe ke-$i naik terukur, bukan 5 menit tetap',
        );
        expect(terminalCalls, 0);
        now = pending.nextRetryAtUtc;
      }
      // Registrasi ulang di tengah eskalasi tidak mereset hitungan.
      await dist.registerPendingKeyRequest(
        groupId: 'grp-c15a',
        senderId: 'bob',
        keyId: 1,
        now: now,
      );
      expect(
        (await _pending(store, t0))!.lastStatus,
        'probeInconclusive:${maxProbes - 1}',
      );
      // Probe ke-batas: terminal jujur, registry dihapus sesudah terbukti.
      await dist.processDuePendingKeyRequests(currentUserId: 'me', now: now);
      expect(probeCalls, maxProbes);
      expect(terminalCalls, 1, reason: 'terminal minta kirim ulang');
      expect(repo.sent, isEmpty, reason: 'tidak request kunci ulang');
      expect(await _pending(store, t0), isNull);
    });

    test('attempt maksimum + state terpasang + probe plaintext terbukti: '
        'pending dihapus tanpa terminal', () async {
      final store = InMemorySenderKeyStore();
      final repo = _MemoryChatRepo();
      final dist = _dist(store: store, repo: repo)
        ..pendingRetrySessionGuard = ((_) => true)
        ..guestCloakGuard = ((_, _) => false);
      var terminalCalls = 0;
      dist.onKeyUnavailableReceived =
          ({
            required String groupId,
            required String senderId,
            required int requestedKeyId,
          }) async {
            terminalCalls++;
          };
      dist.pendingPlaintextProbe =
          ({
            required String groupId,
            required String senderId,
            required int keyId,
          }) async => (
            recoveredCount: 1,
            unrecoverableCounterCount: 0,
            remainingFailedCount: 0,
            fetchFailed: false,
          );
      final t0 = DateTime.utc(2027, 1, 2);
      await store.upsertPendingKeyRequest(
        PendingGroupKeyRequest(
          groupId: 'grp-c15b',
          senderId: 'bob',
          keyId: 1,
          firstSeenAtUtc: t0,
          nextRetryAtUtc: t0,
          attemptCount: GroupKeyDistributionService.maxPendingRetryAttempts,
          lastStatus: 'sent',
        ),
      );
      await _saveState(store, groupId: 'grp-c15b', keyId: 1, at: t0);

      await dist.processDuePendingKeyRequests(currentUserId: 'me', now: t0);
      expect(terminalCalls, 0, reason: 'bisa didekripsi, bukan terminal');
      expect(await _pending(store, t0), isNull);
    });

    test(
      'probe absen/error tak dikenal: attempt tidak naik, pending hidup',
      () async {
        final store = InMemorySenderKeyStore();
        final repo = _MemoryChatRepo();
        final dist = _dist(store: store, repo: repo)
          ..pendingRetrySessionGuard = ((_) => true)
          ..guestCloakGuard = ((_, _) => false);
        final t0 = DateTime.utc(2027, 1, 2);
        await dist.registerPendingKeyRequest(
          groupId: 'grp-c15c',
          senderId: 'bob',
          keyId: 1,
          now: t0,
        );
        await _saveState(store, groupId: 'grp-c15c', keyId: 1, at: t0);

        // Probe absen: bukan bukti dekripsi gagal — tidak terminal,
        // tetapi hitungan + jeda naik terukur (bukan 5 menit selamanya).
        await dist.processDuePendingKeyRequests(currentUserId: 'me', now: t0);
        var pendingAbsent = await _pending(store, t0);
        expect(pendingAbsent!.attemptCount, 0);
        expect(pendingAbsent.lastStatus, 'probeUnavailable:1');
        expect(
          pendingAbsent.nextRetryAtUtc,
          t0.add(const Duration(minutes: 5)),
        );

        // Probe melempar error tak dikenal.
        dist.pendingPlaintextProbe = ({
          required String groupId,
          required String senderId,
          required int keyId,
        }) async => throw StateError('boom');
        await dist.processDuePendingKeyRequests(
          currentUserId: 'me',
          now: t0.add(const Duration(minutes: 5)),
        );
        final pending = await _pending(store, t0);
        expect(pending, isNotNull);
        expect(pending!.attemptCount, 0);
        expect(pending.lastStatus, 'probeUnavailable:2');
        expect(
          pending.nextRetryAtUtc,
          t0.add(const Duration(minutes: 15)),
          reason: 'jeda kedua 10 menit, naik dari 5 menit',
        );
        expect(repo.sent, isEmpty);
      },
    );

    test('terminal runner: hook absen/unproven tidak menghapus registry, '
        'hook terbukti menghapus', () async {
      final store = InMemorySenderKeyStore();
      final repo = _MemoryChatRepo();
      final dist = _dist(store: store, repo: repo)
        ..pendingRetrySessionGuard = ((_) => true)
        ..guestCloakGuard = ((_, _) => false);
      final t0 = DateTime.utc(2027, 1, 2);
      await store.upsertPendingKeyRequest(
        PendingGroupKeyRequest(
          groupId: 'grp-c15d',
          senderId: 'bob',
          keyId: 1,
          firstSeenAtUtc: t0,
          nextRetryAtUtc: t0,
          attemptCount: GroupKeyDistributionService.maxPendingRetryAttempts,
          lastStatus: 'sent',
        ),
      );

      // Hook absen.
      await dist.processDuePendingKeyRequests(currentUserId: 'me', now: t0);
      var pending = await _pending(store, t0);
      expect(pending, isNotNull);
      expect(pending!.lastStatus, 'terminalHookAbsent');

      // Hook ada tetapi penandaan belum terbukti (tanpa kandidat lokal).
      dist.onKeyUnavailableReceived =
          ({
            required String groupId,
            required String senderId,
            required int requestedKeyId,
          }) async => throw const PendingTerminalMarkingUnprovenException(
            PendingKeyEvidence.noLocalCandidate,
          );
      await dist.processDuePendingKeyRequests(
        currentUserId: 'me',
        now: t0.add(const Duration(hours: 1)),
      );
      pending = await _pending(store, t0);
      expect(pending, isNotNull);
      expect(pending!.lastStatus, 'terminalMarkingUnproven');

      // Hook terbukti selesai: registry boleh dihapus.
      dist.onKeyUnavailableReceived = ({
        required String groupId,
        required String senderId,
        required int requestedKeyId,
      }) async {};
      await dist.processDuePendingKeyRequests(
        currentUserId: 'me',
        now: t0.add(const Duration(hours: 2)),
      );
      expect(await _pending(store, t0), isNull);
    });

    test('request langsung fail-closed bila guard null', () async {
      final store = InMemorySenderKeyStore();
      final repo = _MemoryChatRepo();
      final dist = _dist(store: store, repo: repo);

      final blocked = await dist.requestSenderKeyFromMember(
        groupId: 'grp-c15e',
        currentUserId: 'me',
        targetSenderId: 'bob',
        keyId: 1,
      );
      expect(blocked.isSent, isFalse);
      expect(blocked.outcome, SenderKeyRequestOutcome.blockedSessionOrCloak);
      expect(blocked.reason, 'guard_absent');
      expect(repo.sent, isEmpty);

      final sigBlocked = await dist.requestSenderKeyOnSignatureFailure(
        groupId: 'grp-c15e',
        currentUserId: 'me',
        targetSenderId: 'bob',
        keyId: 1,
      );
      expect(sigBlocked, isFalse);
      expect(repo.sent, isEmpty);

      // Guard terpasang dan tidak cloaked: request berjalan.
      dist.guestCloakGuard = (_, _) => false;
      final sent = await dist.requestSenderKeyFromMember(
        groupId: 'grp-c15e',
        currentUserId: 'me',
        targetSenderId: 'bob',
        keyId: 1,
      );
      expect(sent.isSent, isTrue);
      expect(repo.sent, hasLength(1));
    });
  });

  group('C17 terminal unavailable', () {
    String noticePayload() => jsonEncode({
      'type': GroupKeyDistributionService.controlTypeSkUnavailable,
      'payload': SenderKeyUnavailableNotice(
        groupId: 'grp-c17a',
        senderId: 'bob',
        targetRequesterId: 'me',
        requestedKeyId: 1,
        currentKeyId: 2,
        sentAt: DateTime.utc(2027, 1, 2),
      ).toJson(),
    });

    test(
      'hook terminal absen: transient, pending dipertahankan, '
      'bukan processed; hook terbukti: processed + pending dihapus',
      () async {
        final store = InMemorySenderKeyStore();
        final repo = _MemoryChatRepo();
        final dist = _dist(store: store, repo: repo);
        final t0 = DateTime.utc(2027, 1, 2);
        await dist.registerPendingKeyRequest(
          groupId: 'grp-c17a',
          senderId: 'bob',
          keyId: 1,
          now: t0,
        );

        final absent = await dist.handleIncomingSystemControlMessageDetailed(
          senderId: 'bob',
          currentUserId: 'me',
          rawContent: noticePayload(),
        );
        expect(absent.outcome, SystemControlProcessOutcome.transientFailure);
        expect(absent.reason, SkdmFailureReason.terminalMarkingUnproven);
        expect(await _pending(store, t0), isNotNull);

        dist.onKeyUnavailableReceived = ({
          required String groupId,
          required String senderId,
          required int requestedKeyId,
        }) async {};
        final proven = await dist.handleIncomingSystemControlMessageDetailed(
          senderId: 'bob',
          currentUserId: 'me',
          rawContent: noticePayload(),
        );
        expect(proven.outcome, SystemControlProcessOutcome.processed);
        expect(await _pending(store, t0), isNull);
      },
    );

    test('hook nyata tanpa kandidat lokal: transient dan pending tidak '
        'dihapus (tidak loop registrasi ulang)', () async {
      final store = InMemorySenderKeyStore();
      final repo = _MemoryChatRepo();
      final dist = _dist(store: store, repo: repo);
      final t0 = DateTime.utc(2027, 1, 2);
      await store.upsertPendingKeyRequest(
        PendingGroupKeyRequest(
          groupId: 'grp-c17a',
          senderId: 'bob',
          keyId: 1,
          firstSeenAtUtc: t0,
          nextRetryAtUtc: t0,
          attemptCount: 3,
          lastStatus: 'sent',
        ),
      );
      final markingRepo = ChatRepository(_FakeSupabaseService())
        ..loadRoomMessagesOverrideForTest = ((_) async => const []);
      dist.onKeyUnavailableReceived =
          ({
            required String groupId,
            required String senderId,
            required int requestedKeyId,
          }) => markingRepo.markGroupMessagesKeyUnavailable(
            roomId: groupId,
            senderId: senderId,
            keyId: requestedKeyId,
          );

      final result = await dist.handleIncomingSystemControlMessageDetailed(
        senderId: 'bob',
        currentUserId: 'me',
        rawContent: noticePayload(),
      );
      expect(result.outcome, SystemControlProcessOutcome.transientFailure);
      expect(result.reason, SkdmFailureReason.terminalMarkingUnproven);

      // Registrasi ulang sesudahnya merge monoton: attempt tidak reset.
      await dist.registerPendingKeyRequest(
        groupId: 'grp-c17a',
        senderId: 'bob',
        keyId: 1,
        now: t0.add(const Duration(minutes: 1)),
      );
      final pending = await _pending(store, t0);
      expect(pending, isNotNull);
      expect(pending!.attemptCount, 3);
    });

    test('mark tanpa kandidat/raw absen melempar unproven; sudah terminal '
        'cocok adalah bukti sukses', () async {
      final now = DateTime.utc(2027, 1, 2);
      Message msg(String id, String content) => Message(
        id: id,
        roomId: 'grp-c17b',
        senderId: 'bob',
        content: content,
        type: MessageType.text,
        createdAt: now,
        updatedAt: now,
        isEncrypted: true,
      );
      String envelope(int keyId) => GroupMessageEnvelope(
        groupId: 'grp-c17b',
        senderId: 'bob',
        keyId: keyId,
        counter: 0,
        nonceB64: 'bm9uY2U=',
        ciphertextB64: 'eA==',
        signatureB64: 'eQ==',
      ).toJsonString();

      final repo = ChatRepository(_FakeSupabaseService());
      final saved = <Message>[];
      repo.saveLocalMessageOverrideForTest = (m) async => saved.add(m);

      // Tanpa kandidat lokal.
      repo.loadRoomMessagesOverrideForTest = (_) async => const [];
      await expectLater(
        repo.markGroupMessagesKeyUnavailable(
          roomId: 'grp-c17b',
          senderId: 'bob',
          keyId: 4,
        ),
        throwsA(
          isA<PendingTerminalMarkingUnprovenException>().having(
            (e) => e.evidence,
            'evidence',
            PendingKeyEvidence.noLocalCandidate,
          ),
        ),
      );

      // Kandidat pending tetapi envelope mentah absen.
      repo.loadRoomMessagesOverrideForTest = (_) async => [
        msg('m1', GroupE2eeService.pendingKeySentinel),
      ];
      repo.fetchRawMessageContentsOverrideForTest = (_) async => const {};
      await expectLater(
        repo.markGroupMessagesKeyUnavailable(
          roomId: 'grp-c17b',
          senderId: 'bob',
          keyId: 4,
        ),
        throwsA(
          isA<PendingTerminalMarkingUnprovenException>().having(
            (e) => e.evidence,
            'evidence',
            PendingKeyEvidence.rawEnvelopeMissing,
          ),
        ),
      );
      expect(saved, isEmpty);

      // Kandidat cocok ditandai, kandidat lain raw absen: penandaan
      // terbukti tersimpan tetapi hasil keseluruhan bukan sukses.
      repo.loadRoomMessagesOverrideForTest = (_) async => [
        msg('m1', GroupE2eeService.pendingKeySentinel),
        msg('m2', GroupE2eeService.pendingKeySentinel),
      ];
      repo.fetchRawMessageContentsOverrideForTest = (_) async => {
        'm1': envelope(4),
      };
      await expectLater(
        repo.markGroupMessagesKeyUnavailable(
          roomId: 'grp-c17b',
          senderId: 'bob',
          keyId: 4,
        ),
        throwsA(isA<PendingTerminalMarkingUnprovenException>()),
      );
      expect(saved.single.id, 'm1');
      expect(
        saved.single.content,
        GroupE2eeService.unrecoverableCounterSentinel,
      );

      // Sudah terminal dengan keyId cocok: bukti selesai, sukses.
      saved.clear();
      repo.loadRoomMessagesOverrideForTest = (_) async => [
        msg('m1', GroupE2eeService.unrecoverableCounterSentinel),
      ];
      repo.fetchRawMessageContentsOverrideForTest = (_) async => {
        'm1': envelope(4),
      };
      await repo.markGroupMessagesKeyUnavailable(
        roomId: 'grp-c17b',
        senderId: 'bob',
        keyId: 4,
      );
      expect(saved, isEmpty);
    });
  });
}
