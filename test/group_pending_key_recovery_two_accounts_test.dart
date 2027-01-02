import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mekaar_chat/core/utils/e2ee_sentinel_presenter.dart';
import 'package:mekaar_chat/core/utils/group_resend_marker_resolver.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/data/models/group_skdm_models.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';

class _InMemoryDirectTransport {
  final List<({String from, String to, String rawContent})> delivered = [];
  bool failNextSend = false;

  Future<void> send({
    required String from,
    required String to,
    required String rawContent,
  }) async {
    if (failNextSend) {
      failNextSend = false;
      throw Exception('simulasi gagal kirim');
    }
    delivered.add((from: from, to: to, rawContent: rawContent));
  }
}

class _FakeChatRepoForAccount extends Fake implements ChatRepository {
  _FakeChatRepoForAccount({
    required this.accountId,
    required this.transport,
    required this.peerLookup,
  });

  final String accountId;
  final _InMemoryDirectTransport transport;
  final Map<String, String> peerLookup; // roomId -> peerId

  @override
  Future<String> createRoom(
    String otherUserId,
    String type, {
    bool screenshotProtectionEnabled = true,
  }) async {
    final pair = [accountId, otherUserId]..sort();
    final roomId = 'direct:${pair[0]}:${pair[1]}';
    peerLookup[roomId] = otherUserId;
    return roomId;
  }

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
    final to = peerLookup[roomId] ?? 'unknown';
    await transport.send(from: accountId, to: to, rawContent: content);
    final now = DateTime.now().toUtc();
    return Message(
      id: 'ctrl-${transport.delivered.length}',
      roomId: roomId,
      senderId: accountId,
      content: content,
      type: type,
      isEncrypted: true,
      createdAt: now,
      updatedAt: now,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('T1 — Pemulihan pending key grup & diagnostik SKDM aman', () {
    const groupId = 'grp-tim-mekaar';
    const userA = 'acct-a';
    const userB = 'acct-b';
    const userC = 'acct-c';

    late _InMemoryDirectTransport transport;
    late Map<String, String> peerLookup;
    late Map<String, String> pubKeyByUser;
    late Set<String> activeMembers;

    late InMemorySenderKeyStore storeA;
    late InMemorySenderKeyStore storeB;
    late InMemorySenderKeyStore storeC;
    late GroupE2eeService e2eeA;
    late GroupE2eeService e2eeB;
    late GroupE2eeService e2eeC;
    late GroupKeyDistributionService distA;
    late GroupKeyDistributionService distB;
    late GroupKeyDistributionService distC;

    setUp(() async {
      FlutterSecureStorage.setMockInitialValues(<String, String>{});
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final ed = Ed25519();
      final kpA = await ed.newKeyPair();
      final kpB = await ed.newKeyPair();
      final kpC = await ed.newKeyPair();
      pubKeyByUser = {
        userA: base64Encode((await kpA.extractPublicKey()).bytes),
        userB: base64Encode((await kpB.extractPublicKey()).bytes),
        userC: base64Encode((await kpC.extractPublicKey()).bytes),
      };
      activeMembers = {userA, userB};
      transport = _InMemoryDirectTransport();
      peerLookup = {};

      storeA = InMemorySenderKeyStore();
      storeB = InMemorySenderKeyStore();
      storeC = InMemorySenderKeyStore();
      e2eeA = GroupE2eeService(store: storeA, initialIdentityKeyPair: kpA);
      e2eeB = GroupE2eeService(store: storeB, initialIdentityKeyPair: kpB);
      e2eeC = GroupE2eeService(store: storeC, initialIdentityKeyPair: kpC);

      Future<bool> verifyMember(String gid, String s, String r) async =>
          gid == groupId &&
          activeMembers.contains(s) &&
          activeMembers.contains(r);

      Future<String?> resolveKey(String uid) async => pubKeyByUser[uid];

      distA = GroupKeyDistributionService(
        groupE2eeService: e2eeA,
        chatRepository: _FakeChatRepoForAccount(
          accountId: userA,
          transport: transport,
          peerLookup: peerLookup,
        ),
        senderKeyStore: storeA,
        supabaseService: SupabaseService(),
        identityKeyResolver: resolveKey,
        membershipVerifier: verifyMember,
      );
      distB = GroupKeyDistributionService(
        groupE2eeService: e2eeB,
        chatRepository: _FakeChatRepoForAccount(
          accountId: userB,
          transport: transport,
          peerLookup: peerLookup,
        ),
        senderKeyStore: storeB,
        supabaseService: SupabaseService(),
        identityKeyResolver: resolveKey,
        membershipVerifier: verifyMember,
      );
      distC = GroupKeyDistributionService(
        groupE2eeService: e2eeC,
        chatRepository: _FakeChatRepoForAccount(
          accountId: userC,
          transport: transport,
          peerLookup: peerLookup,
        ),
        senderKeyStore: storeC,
        supabaseService: SupabaseService(),
        identityKeyResolver: resolveKey,
        membershipVerifier: verifyMember,
      );
    });

    test(
      'grup_pending_key_sembuh_satu_perangkat_dua_akun',
      () async {
        // Skenario 1: Distribusi mendahului enkripsi pesan pertama (counter = 0)
        await distA.distributeSenderKeyToGroupMembers(
          groupId: groupId,
          currentUserId: userA,
          memberUserIds: [userB],
        );
        expect(transport.delivered.length, equals(1));
        final env0 = await e2eeA.encryptGroupMessage(
          groupId: groupId,
          senderId: userA,
          plaintext: 'Pesan pertama A (counter 0)',
        );
        expect(env0.counter, equals(0));

        // B menerima dan memproses SKDM dari A -> reason == none
        final skdmResB = await distB.handleIncomingSystemControlMessageDetailed(
          senderId: userA,
          currentUserId: userB,
          rawContent: transport.delivered.removeAt(0).rawContent,
        );
        expect(skdmResB.outcome, SystemControlProcessOutcome.processed);
        expect(skdmResB.reason, SkdmFailureReason.none);

        // B mendekripsi pesan pertama (counter 0) tanpa pending key!
        expect(
          await e2eeB.decryptGroupMessage(
            groupId: groupId,
            senderId: userA,
            envelope: env0,
          ),
          equals('Pesan pertama A (counter 0)'),
        );

        // Arah balik: B -> A
        await distB.distributeSenderKeyToGroupMembers(
          groupId: groupId,
          currentUserId: userB,
          memberUserIds: [userA],
        );
        final envB0 = await e2eeB.encryptGroupMessage(
          groupId: groupId,
          senderId: userB,
          plaintext: 'Balasan pertama B',
        );
        final skdmResA = await distA.handleIncomingSystemControlMessageDetailed(
          senderId: userB,
          currentUserId: userA,
          rawContent: transport.delivered.removeAt(0).rawContent,
        );
        expect(skdmResA.outcome, SystemControlProcessOutcome.processed);
        expect(skdmResA.reason, SkdmFailureReason.none);
        expect(
          await e2eeA.decryptGroupMessage(
            groupId: groupId,
            senderId: userB,
            envelope: envB0,
          ),
          equals('Balasan pertama B'),
        );

        // Skenario 2: Anggota C bergabung sesudah A mengirim pesan counter 0 & 1
        final env1 = await e2eeA.encryptGroupMessage(
          groupId: groupId,
          senderId: userA,
          plaintext: 'Pesan lama A (counter 1)',
        );
        activeMembers.add(userC);
        await distA.distributeSenderKeyToGroupMembers(
          groupId: groupId,
          currentUserId: userA,
          memberUserIds: [userC],
          forceResend: true,
        );
        final skdmResC = await distC.handleIncomingSystemControlMessageDetailed(
          senderId: userA,
          currentUserId: userC,
          rawContent: transport.delivered.removeAt(0).rawContent,
        );
        expect(skdmResC.outcome, SystemControlProcessOutcome.processed);
        expect(skdmResC.reason, SkdmFailureReason.none);

        // Pesan baru (counter 2) terdekripsi normal oleh C
        final env2 = await e2eeA.encryptGroupMessage(
          groupId: groupId,
          senderId: userA,
          plaintext: 'Pesan baru setelah C masuk',
        );
        expect(env2.counter, equals(2));
        expect(
          await e2eeC.decryptGroupMessage(
            groupId: groupId,
            senderId: userA,
            envelope: env2,
          ),
          equals('Pesan baru setelah C masuk'),
        );

        // Pesan lama (counter 1) sudah terlewati -> unrecoverable (GroupE2eeReplayOrMissingKeyException)
        await expectLater(
          e2eeC.decryptGroupMessage(
            groupId: groupId,
            senderId: userA,
            envelope: env1,
          ),
          throwsA(isA<GroupE2eeReplayOrMissingKeyException>()),
        );

        // Skenario 3: SK Request baru setelah SKDM lama tersembunyi menghasilkan SKDM segar
        distB.guestCloakGuard = (_, _) => false;
        await distB.requestSenderKeyFromMember(
          groupId: groupId,
          currentUserId: userB,
          targetSenderId: userA,
          keyId: env0.keyId,
        );
        final reqRes = await distA.handleIncomingSystemControlMessageDetailed(
          senderId: userB,
          currentUserId: userA,
          rawContent: transport.delivered.removeAt(0).rawContent,
        );
        expect(reqRes.outcome, SystemControlProcessOutcome.processed);
        expect(reqRes.reason, SkdmFailureReason.none);

        // A membalas SKDM segar (counter 3) -> B memproses & mendekripsi pesan counter 3
        final env3 = await e2eeA.encryptGroupMessage(
          groupId: groupId,
          senderId: userA,
          plaintext: 'Pesan pasca SK Request',
        );
        final replyRes = await distB.handleIncomingSystemControlMessageDetailed(
          senderId: userA,
          currentUserId: userB,
          rawContent: transport.delivered.removeAt(0).rawContent,
        );
        expect(replyRes.outcome, SystemControlProcessOutcome.processed);
        expect(replyRes.reason, SkdmFailureReason.none);
        expect(
          await e2eeB.decryptGroupMessage(
            groupId: groupId,
            senderId: userA,
            envelope: env3,
          ),
          equals('Pesan pasca SK Request'),
        );

        // Skenario 4: Skipped message keys terbatas di penerima (out-of-order + zeroisasi replay)
        final env4 = await e2eeA.encryptGroupMessage(
          groupId: groupId,
          senderId: userA,
          plaintext: 'Pesan out-of-order 4',
        );
        final env5 = await e2eeA.encryptGroupMessage(
          groupId: groupId,
          senderId: userA,
          plaintext: 'Pesan out-of-order 5',
        );
        expect(
          await e2eeB.decryptGroupMessage(
            groupId: groupId,
            senderId: userA,
            envelope: env5,
          ),
          equals('Pesan out-of-order 5'),
        );
        expect(
          await e2eeB.decryptGroupMessage(
            groupId: groupId,
            senderId: userA,
            envelope: env4,
          ),
          equals('Pesan out-of-order 4'),
        );
        // Zeroisasi sekali pakai: replay env4 harus ditolak
        await expectLater(
          e2eeB.decryptGroupMessage(
            groupId: groupId,
            senderId: userA,
            envelope: env4,
          ),
          throwsA(isA<GroupE2eeReplayOrMissingKeyException>()),
        );
      },
    );

    test(
      'ensureSenderKeyDistributedBeforeEncrypt selalu memeriksa anggota aktif segar dan identitas sebelum enkripsi (R1b)',
      () async {
        var fetchCalls = 0;
        var distributeCalls = 0;
        var serverMembers = <String>[userA, userB];

        Future<List<String>> fetchMembers() async {
          fetchCalls++;
          return List<String>.from(serverMembers);
        }

        Future<void> distribute(List<String> peers) async {
          distributeCalls++;
          final rec = await e2eeA.getOrGenerateOurSenderKey(groupId);
          await storeA.recordDistributionIntent(
            groupId,
            rec.keyId,
            peers,
            expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes,
          );
          await storeA.confirmDistributionSent(
            groupId,
            rec.keyId,
            peers,
            expectedSigningPublicKeyBytes: rec.signingPublicKeyBytes,
          );
        }

        // Pesan ke-1: fetch anggota + distribusi dijalankan sebelum enkripsi
        final ran1 = await ChatRepository.ensureSenderKeyDistributedBeforeEncrypt(
          roomId: groupId,
          currentUserId: userA,
          store: storeA,
          fetchActiveMemberIds: fetchMembers,
          distributeToMembers: distribute,
        );
        expect(ran1, isTrue);
        expect(fetchCalls, equals(1));
        expect(distributeCalls, equals(1));

        // Pesan ke-2 & ke-3: R1b menghapus fast-path nol-network agar cek
        // identitas & anggota baru selalu berjalan sebelum enkripsi.
        for (var i = 0; i < 2; i++) {
          final ranN =
              await ChatRepository.ensureSenderKeyDistributedBeforeEncrypt(
            roomId: groupId,
            currentUserId: userA,
            store: storeA,
            fetchActiveMemberIds: fetchMembers,
            distributeToMembers: distribute,
          );
          expect(ranN, isTrue);
        }
        expect(fetchCalls, equals(3));
        expect(distributeCalls, equals(3));

        // Anggota baru C masuk di server -> terambil dan didistribusikan sebelum enkripsi
        serverMembers = [userA, userB, userC];
        final ranAfterJoin =
            await ChatRepository.ensureSenderKeyDistributedBeforeEncrypt(
          roomId: groupId,
          currentUserId: userA,
          store: storeA,
          fetchActiveMemberIds: fetchMembers,
          distributeToMembers: distribute,
        );
        expect(ranAfterJoin, isTrue);
        expect(fetchCalls, equals(4));
        expect(distributeCalls, equals(4));

        // Rotasi keyId -> distribusi aktif lagi untuk keyId baru
        await e2eeA.generateSenderKey(groupId, keyId: 2);
        final ranAfterRotate =
            await ChatRepository.ensureSenderKeyDistributedBeforeEncrypt(
          roomId: groupId,
          currentUserId: userA,
          store: storeA,
          fetchActiveMemberIds: fetchMembers,
          distributeToMembers: distribute,
        );
        expect(ranAfterRotate, isTrue);
        expect(fetchCalls, equals(5));
        expect(distributeCalls, equals(5));
      },
    );

    test('matriks diagnostik kategori SkdmFailureReason aman', () async {
      // 1. parseFailed
      final parseRes = await distB.handleIncomingSystemControlMessageDetailed(
        senderId: userA,
        currentUserId: userB,
        rawContent: 'bukan-json',
      );
      expect(parseRes.reason, SkdmFailureReason.parseFailed);

      // 2. unsupportedVersion
      final badVerRes = await distB.handleIncomingSystemControlMessageDetailed(
        senderId: userA,
        currentUserId: userB,
        rawContent: jsonEncode({
          'type': GroupKeyDistributionService.controlTypeSkdm,
          'payload': {'v': 1},
        }),
      );
      expect(badVerRes.reason, SkdmFailureReason.unsupportedVersion);

      // 3. senderMismatch
      final recA = await e2eeA.getOrGenerateOurSenderKey(groupId);
      final skdmA = await distA.buildSignedSkdm(recA, userA);
      final mismatchRes = await distB.verifyAndProcessSkdmDetailed(
        skdmA,
        expectedSenderId: userB,
        currentUserId: userB,
      );
      expect(mismatchRes.reason, SkdmFailureReason.senderMismatch);

      // 4. membershipDenied
      final deniedRes = await distB.verifyAndProcessSkdmDetailed(
        skdmA,
        expectedSenderId: userA,
        currentUserId: userC, // bukan anggota aktif
      );
      expect(deniedRes.reason, SkdmFailureReason.membershipDenied);

      // 5. signatureInvalidFreshKey (bahkan kunci segar dari profil tidak cocok)
      final origKeyA = pubKeyByUser[userA]!;
      pubKeyByUser[userA] = pubKeyByUser[userB]!;
      distB.clearSession();
      final badSigRes = await distB.verifyAndProcessSkdmDetailed(
        skdmA,
        expectedSenderId: userA,
        currentUserId: userB,
      );
      expect(badSigRes.reason, SkdmFailureReason.signatureInvalidFreshKey);
      pubKeyByUser[userA] = origKeyA;

      // 6. identityKeyMissing
      final savedKeyA = pubKeyByUser.remove(userA)!;
      distB.clearSession();
      final missingKeyRes = await distB.verifyAndProcessSkdmDetailed(
        skdmA,
        expectedSenderId: userA,
        currentUserId: userB,
      );
      expect(missingKeyRes.outcome, SystemControlProcessOutcome.transientFailure);
      expect(missingKeyRes.reason, SkdmFailureReason.identityKeyMissing);
      pubKeyByUser[userA] = savedKeyA;

      // 7. sendFailed pada balasan SK Request
      transport.failNextSend = true;
      final req = SenderKeyRequest(
        groupId: groupId,
        requesterId: userB,
        targetSenderId: userA,
        keyId: 1,
        requestedAt: DateTime.now().toUtc(),
      );
      final sendFailRes = await distA.handleIncomingSystemControlMessageDetailed(
        senderId: userB,
        currentUserId: userA,
        rawContent: jsonEncode({
          'type': GroupKeyDistributionService.controlTypeSkRequest,
          'payload': req.toJson(),
        }),
      );
      expect(sendFailRes.outcome, SystemControlProcessOutcome.transientFailure);
      expect(sendFailRes.reason, SkdmFailureReason.sendFailed);
    });

    testWidgets(
      'ChatBubble menampilkan pesan jujur & tombol Minta kirim ulang untuk unrecoverableCounterSentinel',
      (tester) async {
        Message? requested;
        final msg = Message(
          id: 'msg-old-1',
          roomId: groupId,
          senderId: userB,
          content: GroupE2eeService.unrecoverableCounterSentinel,
          type: MessageType.text,
          isEncrypted: true,
          createdAt: DateTime.now().toUtc(),
          updatedAt: DateTime.now().toUtc(),
        );

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: ChatBubble(
                  message: msg,
                  isMe: false,
                  onRequestResend: (m) => requested = m,
                ),
              ),
            ),
          ),
        );

        expect(
          find.text(E2eeSentinelPresenter.staleOrUnrecoverableText),
          findsOneWidget,
        );
        expect(find.text('Minta kirim ulang'), findsOneWidget);

        await tester.tap(find.text('Minta kirim ulang'));
        await tester.pump();
        expect(requested?.id, equals('msg-old-1'));
      },
    );

    testWidgets(
      'ChatBubble menampilkan penanda & tombol Kirim ulang pesan pada pesan asli bagi pengirim asli dan menyembunyikannya bagi pihak lain (Opsi A)',
      (tester) async {
        Message? approved;
        final t0 = DateTime.parse('2026-12-23T08:58:00Z');
        final t1 = DateTime.parse('2026-12-23T09:00:00Z');
        final original = Message(
          id: 'msg-orig-1',
          roomId: groupId,
          senderId: userA,
          content: 'Isi penting yang terlewat',
          type: MessageType.text,
          isEncrypted: true,
          createdAt: t0,
          updatedAt: t0,
        );
        final resendReqMsg = Message(
          id: 'msg-req-1',
          roomId: groupId,
          senderId: userB,
          content: GroupE2eeService.groupResendRequestText,
          type: MessageType.text,
          replyToId: original.id,
          isEncrypted: true,
          createdAt: t1,
          updatedAt: t1,
        );

        final senderMarkers = GroupResendMarkerResolver.resolve(
          messages: [original, resendReqMsg],
          currentUserId: userA,
          isGroup: true,
        );
        expect(senderMarkers[original.id]?.canApprove, isTrue);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: ChatBubble(
                  message: original,
                  isMe: true,
                  resendMarker: senderMarkers[original.id],
                  onApproveResend: (m) => approved = m,
                ),
              ),
            ),
          ),
        );

        expect(find.text('Diminta kirim ulang'), findsOneWidget);
        expect(find.text('Kirim ulang pesan'), findsOneWidget);
        await tester.tap(find.text('Kirim ulang pesan'));
        await tester.pump();
        expect(approved?.id, equals('msg-orig-1'));

        // Peminta -> tombol Kirim ulang pesan tidak tampil
        final requesterMarkers = GroupResendMarkerResolver.resolve(
          messages: [original, resendReqMsg],
          currentUserId: userB,
          isGroup: true,
        );
        expect(requesterMarkers[original.id]?.canApprove, isFalse);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: ChatBubble(
                  message: original,
                  isMe: false,
                  resendMarker: requesterMarkers[original.id],
                  onApproveResend: (m) => approved = m,
                ),
              ),
            ),
          ),
        );
        expect(find.text('Kirim ulang pesan'), findsNothing);
        expect(
          find.text('Permintaan kirim ulang sudah dikirim'),
          findsOneWidget,
        );
      },
    );

    test(
      'pemeriksaan struktural: distribusi SKDM mendahului enkripsi, createGroupRoom RPC & forceResend aktif',
      () {
        final src =
            File('lib/data/repositories/chat_repository.dart').readAsStringSync();

        final distMatch = RegExp(
          r'await\s+_ensureSenderKeyDistributedToGroupMembers\(\s*roomId,\s*userId,?\s*\);',
        ).firstMatch(src);
        final distIdx = distMatch?.start ?? -1;
        final encIdx = src.indexOf(
          'GroupE2eeService.instance.encryptGroupMessage(',
          distIdx > -1 ? distIdx : 0,
        );
        expect(distIdx, greaterThan(-1));
        expect(encIdx, greaterThan(distIdx));

        // createGroupRoom jalur RPC memanggil distributeAfterCreateGroup -> distributeSenderKeyToGroupMembers
        final createGroupIdx = src.indexOf('Future<String> createGroupRoom(');
        final fallbackIdx = src.indexOf(
          "from('chat_rooms')",
          createGroupIdx,
        );
        final rpcSegment = src.substring(createGroupIdx, fallbackIdx);
        expect(
          rpcSegment.contains('distributeAfterCreateGroup('),
          isTrue,
        );
        expect(
          src.contains('distributeSenderKeyToGroupMembers('),
          isTrue,
        );

        // addGroupParticipants memakai distributeToAddedGroupParticipants yang meneruskan forceResend: true
        final addIdx = src.indexOf('Future<List<String>> addGroupParticipants(');
        final removeIdx = src.indexOf(
          'Future<void> removeGroupParticipant(',
          addIdx,
        );
        final addSegment = src.substring(addIdx, removeIdx);
        expect(addSegment.contains('distributeToAddedGroupParticipants('), isTrue);
        final helperIdx = src.indexOf('distributeToAddedGroupParticipants({');
        final helperSegment = src.substring(helperIdx, addIdx);
        expect(helperSegment.contains('forceResend: true'), isTrue);
      },
    );
  });
}
