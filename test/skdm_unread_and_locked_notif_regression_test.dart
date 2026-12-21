import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/services/locked_notification_policy.dart';
import 'package:mekaar_chat/data/models/group_skdm_models.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';

class _StubSupabaseService extends SupabaseService {
  final String _uid;
  _StubSupabaseService([this._uid = 'user-v1']);

  @override
  String? get currentUserId => _uid;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const skdmPayload =
      '{"type":"group_skdm","payload":{"v":2,"gid":"grp-1","sid":"user-v2","kid":1,"ctr":0,"ck":"CK_TEST","spk":"SPK_TEST","ts":"2026-12-21T14:00:00Z","sig":"SIG_TEST"}}';
  final fixedUtc = DateTime.parse('2026-12-21T14:00:00Z');

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('T1 — Ketahanan SKDM & scoping identitas Ed25519', () {
    test('grup_campuran_v1_v2_pesan_lawan_terdekripsi_kedua_arah', () async {
      // 1. Ganti akun di 1 perangkat tidak boleh memakai cache kunci Ed25519 akun lain.
      final sharedStore = InMemorySenderKeyStore();
      final singleDeviceE2ee = GroupE2eeService(store: sharedStore);
      final pubA = await singleDeviceE2ee.getIdentityPublicKey(userId: 'acct-v1');
      final pubB = await singleDeviceE2ee.getIdentityPublicKey(userId: 'acct-v2');
      expect(base64Encode(pubA), isNot(equals(base64Encode(pubB))));

      // 2. SKDM yang gagal sementara (transientFailure) TIDAK masuk _processedControlMessageIds
      //    dan TIDAK memanggil hideMessageForMe, tetap tidak tampil di UI/preview;
      //    lalu saat berhasil pada percobaan berikutnya baru disembunyikan & memicu retry grup.
      final repo = ChatRepository(_StubSupabaseService('acct-v1'));
      final hiddenIds = <String>[];
      var retryTriggers = 0;
      var attempt = 0;

      repo.decryptDirectOverrideForTest = (_, _) async => skdmPayload;
      repo.hideMessageOverrideForTest = (id, {roomId}) async {
        hiddenIds.add(id);
      };
      repo.retryGroupTriggerOverrideForTest = (_) => retryTriggers++;
      repo.controlOutcomeHandlerOverrideForTest = ({
        required senderId,
        required currentUserId,
        required rawContent,
      }) async {
        attempt++;
        return attempt == 1
            ? SystemControlProcessOutcome.transientFailure
            : SystemControlProcessOutcome.processed;
      };

      final skdmMsg = Message(
        id: 'skdm-retry-1',
        roomId: 'dm-v1-v2',
        senderId: 'acct-v2',
        content: 'enc:skdm-retry-1',
        type: MessageType.system,
        isEncrypted: true,
        createdAt: fixedUtc,
        updatedAt: fixedUtc,
      );

      final firstTry = await repo.decryptAndHandleDirectMessage(
        roomId: 'dm-v1-v2',
        msg: skdmMsg,
      );
      expect(firstTry.isControl, isTrue);
      expect(firstTry.handledByControl, isFalse);
      expect(firstTry.shouldHidePermanently, isFalse);
      expect(hiddenIds, isEmpty);
      expect(retryTriggers, 0);

      // Percobaan kedua setelah gangguan selesai -> berhasil & disembunyikan permanen.
      final secondTry = await repo.decryptAndHandleDirectMessage(
        roomId: 'dm-v1-v2',
        msg: skdmMsg,
      );
      expect(secondTry.isControl, isTrue);
      expect(secondTry.handledByControl, isTrue);
      expect(secondTry.shouldHidePermanently, isTrue);
      expect(hiddenIds, contains('skdm-retry-1'));
      expect(retryTriggers, 1);

      // 3. Dua arah pesan grup (v1 <-> v2) terdekripsi sempurna setelah state terdaftar.
      final ed25519 = Ed25519();
      final v1Crypto = GroupE2eeService(
        store: InMemorySenderKeyStore(),
        initialIdentityKeyPair: await ed25519.newKeyPair(),
      );
      final v2Crypto = GroupE2eeService(
        store: InMemorySenderKeyStore(),
        initialIdentityKeyPair: await ed25519.newKeyPair(),
      );
      final rec1 = await v1Crypto.generateSenderKey('grp-live', keyId: 1);
      final rec2 = await v2Crypto.generateSenderKey('grp-live', keyId: 1);
      await v2Crypto.registerSenderKeyState(
        groupId: 'grp-live',
        senderId: 'acct-v1',
        keyId: rec1.keyId,
        chainKey: rec1.chainKey,
        signingPublicKeyBytes: rec1.signingPublicKeyBytes,
        counter: rec1.counter,
      );
      await v1Crypto.registerSenderKeyState(
        groupId: 'grp-live',
        senderId: 'acct-v2',
        keyId: rec2.keyId,
        chainKey: rec2.chainKey,
        signingPublicKeyBytes: rec2.signingPublicKeyBytes,
        counter: rec2.counter,
      );

      final env1 = await v1Crypto.encryptGroupMessage(
        groupId: 'grp-live',
        senderId: 'acct-v1',
        plaintext: 'Dari v1 ke v2',
      );
      final env2 = await v2Crypto.encryptGroupMessage(
        groupId: 'grp-live',
        senderId: 'acct-v2',
        plaintext: 'Dari v2 ke v1',
      );
      expect(
        await v2Crypto.decryptGroupMessage(
          groupId: 'grp-live',
          senderId: 'acct-v1',
          envelopeJson: env1.toJsonString(),
        ),
        'Dari v1 ke v2',
      );
      expect(
        await v1Crypto.decryptGroupMessage(
          groupId: 'grp-live',
          senderId: 'acct-v2',
          envelopeJson: env2.toJsonString(),
        ),
        'Dari v2 ke v1',
      );
    });

    test('Matriks kegagalan SKDM: transient vs permanentReject', () async {
      final ed = Ed25519();
      final senderIdKp = await ed.newKeyPair();
      final senderPub = await senderIdKp.extractPublicKey();
      final wrongIdKp = await ed.newKeyPair();
      final wrongPub = await wrongIdKp.extractPublicKey();
      final senderCrypto = GroupE2eeService(
        store: InMemorySenderKeyStore(),
        initialIdentityKeyPair: senderIdKp,
      );
      final receiverCrypto = GroupE2eeService(store: InMemorySenderKeyStore());
      final rec = await senderCrypto.generateSenderKey('grp-mat', keyId: 1);

      Future<SenderKeyDistributionMessage> signWith(
        SimpleKeyPair kp, {
        int version = SenderKeyDistributionMessage.currentVersion,
        String senderId = 'sender-1',
        DateTime? createdAt,
      }) async {
        final ts = (createdAt ?? fixedUtc).toUtc();
        final canonical = SenderKeyDistributionMessage.buildCanonicalPayload(
          groupId: rec.groupId,
          senderId: senderId,
          keyId: rec.keyId,
          counter: rec.counter,
          chainKeyB64: base64Encode(rec.chainKey),
          signingPubKeyB64: base64Encode(rec.signingPublicKeyBytes),
          isoTime: ts.toIso8601String(),
        );
        final sig = await ed.sign(utf8.encode(canonical), keyPair: kp);
        return SenderKeyDistributionMessage(
          version: version,
          groupId: rec.groupId,
          senderId: senderId,
          keyId: rec.keyId,
          counter: rec.counter,
          chainKey: rec.chainKey,
          signingPublicKeyBytes: rec.signingPublicKeyBytes,
          createdAt: ts,
          signatureB64: base64Encode(sig.bytes),
        );
      }

      // 1. Transient: cek membership throw error jaringan
      final svcNetErr = GroupKeyDistributionService(
        groupE2eeService: receiverCrypto,
        senderKeyStore: InMemorySenderKeyStore(),
        identityKeyResolver: (_) async => base64Encode(senderPub.bytes),
        membershipVerifier: (_, _, _) async => throw Exception('offline'),
      );
      final validSkdm = await signWith(senderIdKp);
      expect(
        await svcNetErr.verifyAndProcessSkdmWithOutcome(
          validSkdm,
          expectedSenderId: 'sender-1',
          currentUserId: 'recv-1',
          now: fixedUtc,
        ),
        SystemControlProcessOutcome.transientFailure,
      );

      // 2. Transient: identitas profil belum tersedia (null)
      final svcNoId = GroupKeyDistributionService(
        groupE2eeService: receiverCrypto,
        senderKeyStore: InMemorySenderKeyStore(),
        identityKeyResolver: (_) async => null,
        membershipVerifier: (_, _, _) async => true,
      );
      expect(
        await svcNoId.verifyAndProcessSkdmWithOutcome(
          validSkdm,
          expectedSenderId: 'sender-1',
          currentUserId: 'recv-1',
          now: fixedUtc,
        ),
        SystemControlProcessOutcome.transientFailure,
      );

      // 3. Permanent: tanda tangan tidak valid dengan kunci segar
      final svcBadSig = GroupKeyDistributionService(
        groupE2eeService: receiverCrypto,
        senderKeyStore: InMemorySenderKeyStore(),
        identityKeyResolver: (_) async => base64Encode(wrongPub.bytes),
        membershipVerifier: (_, _, _) async => true,
      );
      expect(
        await svcBadSig.verifyAndProcessSkdmWithOutcome(
          validSkdm,
          expectedSenderId: 'sender-1',
          currentUserId: 'recv-1',
          now: fixedUtc,
        ),
        SystemControlProcessOutcome.permanentReject,
      );

      // 4. Permanent: bukan anggota aktif (terkonfirmasi server)
      final svcNotMember = GroupKeyDistributionService(
        groupE2eeService: receiverCrypto,
        senderKeyStore: InMemorySenderKeyStore(),
        identityKeyResolver: (_) async => base64Encode(senderPub.bytes),
        membershipVerifier: (_, _, _) async => false,
      );
      expect(
        await svcNotMember.verifyAndProcessSkdmWithOutcome(
          validSkdm,
          expectedSenderId: 'sender-1',
          currentUserId: 'recv-1',
          now: fixedUtc,
        ),
        SystemControlProcessOutcome.permanentReject,
      );

      // 5. Permanent: versi tidak didukung & kedaluwarsa & senderId tidak cocok
      final oldSkdm = await signWith(
        senderIdKp,
        createdAt: fixedUtc.subtract(const Duration(days: 40)),
      );
      final wrongSenderSkdm = await signWith(senderIdKp, senderId: 'impostor');
      final badVerSkdm = await signWith(senderIdKp, version: 1);

      final svcOk = GroupKeyDistributionService(
        groupE2eeService: receiverCrypto,
        senderKeyStore: InMemorySenderKeyStore(),
        identityKeyResolver: (_) async => base64Encode(senderPub.bytes),
        membershipVerifier: (_, _, _) async => true,
      );
      expect(
        await svcOk.verifyAndProcessSkdmWithOutcome(
          oldSkdm,
          expectedSenderId: 'sender-1',
          currentUserId: 'recv-1',
          now: fixedUtc,
        ),
        SystemControlProcessOutcome.permanentReject,
      );
      expect(
        await svcOk.verifyAndProcessSkdmWithOutcome(
          wrongSenderSkdm,
          expectedSenderId: 'sender-1',
          currentUserId: 'recv-1',
          now: fixedUtc,
        ),
        SystemControlProcessOutcome.permanentReject,
      );
      expect(
        await svcOk.verifyAndProcessSkdmWithOutcome(
          badVerSkdm,
          expectedSenderId: 'sender-1',
          currentUserId: 'recv-1',
          now: fixedUtc,
        ),
        SystemControlProcessOutcome.permanentReject,
      );
    });
  });

  group('T2 — Badge belum dibaca menghormati local_last_read_at di jalur RPC', () {
    test('badge_belum_dibaca_tidak_muncul_lagi_setelah_kill', () async {
      final repo = ChatRepository(_StubSupabaseService('me'));
      final localReadAt = DateTime.parse('2026-12-21T14:00:00Z');

      // 1. Setelah baca 1:1 & kill/cold start: server masih melaporkan 5 (bukti baca nonaktif
      //    atau refresh dimulai sebelum markRoomRead), tetapi pesan terakhir <= localReadAt -> badge 0.
      final afterKill = await repo.resolveRpcUnreadCount(
        roomId: 'dm-1',
        userId: 'me',
        serverUnreadCount: 5,
        lastMessageTime: DateTime.parse('2026-12-21T13:59:59Z'),
        hiddenMsgIds: const {},
        localLastReadOverride: localReadAt,
      );
      expect(afterKill, 0);

      // 2. Pesan baru masuk sesudah penanda baca lokal -> badge 1.
      final afterNewMsg = await repo.resolveRpcUnreadCount(
        roomId: 'dm-1',
        userId: 'me',
        serverUnreadCount: 5,
        lastMessageTime: DateTime.parse('2026-12-21T14:01:00Z'),
        hiddenMsgIds: const {},
        localLastReadOverride: localReadAt,
        countAfterLocalReadOverride: (_) async => 1,
      );
      expect(afterNewMsg, 1);

      // 3. Jika serverUnreadCount sudah 0 (bukti baca aktif & server up-to-date) -> tetap 0.
      final serverZero = await repo.resolveRpcUnreadCount(
        roomId: 'dm-1',
        userId: 'me',
        serverUnreadCount: 0,
        lastMessageTime: DateTime.parse('2026-12-21T14:01:00Z'),
        hiddenMsgIds: const {},
        localLastReadOverride: localReadAt,
      );
      expect(serverZero, 0);
    });
  });

  group('T3 — Notifikasi terkunci generik penuh tanpa sidik jari PIN', () {
    test('notifikasi_terkunci_generik_penuh_tanpa_sidik_jari_pin', () {
      final kinds = [
        LockedNotificationKind.message,
        LockedNotificationKind.call,
        LockedNotificationKind.sos,
      ];
      final bools = [false, true];

      // Saat TERKUNCI: perilaku PIN utama ('master') dan PIN kedua ('decoy')
      // WAJIB 100% IDENTIK di seluruh kombinasi (vault/non-vault, saklar, mute, jenis event).
      for (final enabled in bools) {
        for (final isVault in bools) {
          for (final isMuted in bools) {
            for (final kind in kinds) {
              final masterAction = LockedNotificationPolicy.evaluate(
                isLocked: true,
                lockedNotificationsEnabled: enabled,
                kind: kind,
                isVaultRestricted: isVault,
                isRoomMuted: isMuted,
                sessionMode: 'master',
              );
              final decoyAction = LockedNotificationPolicy.evaluate(
                isLocked: true,
                lockedNotificationsEnabled: enabled,
                kind: kind,
                isVaultRestricted: isVault,
                isRoomMuted: isMuted,
                sessionMode: 'decoy',
              );
              expect(
                decoyAction,
                equals(masterAction),
                reason:
                    'Sidik jari PIN bocor: enabled=$enabled vault=$isVault muted=$isMuted kind=$kind',
              );

              // Kontrak hasil pasti saat terkunci:
              final LockedNotificationAction expected;
              if (kind == LockedNotificationKind.sos) {
                expected = LockedNotificationAction.showGeneric;
              } else if (isMuted) {
                expected = LockedNotificationAction.suppressSilent;
              } else {
                expected = enabled
                    ? LockedNotificationAction.showGeneric
                    : LockedNotificationAction.suppressSilent;
              }
              expect(masterAction, equals(expected));
            }
          }
        }
      }

      // Saat TERBUKA di sesi PIN kedua ('decoy'): kontak vault tetap senyap.
      expect(
        LockedNotificationPolicy.evaluate(
          isLocked: false,
          lockedNotificationsEnabled: true,
          kind: LockedNotificationKind.message,
          isVaultRestricted: true,
          sessionMode: 'decoy',
        ),
        LockedNotificationAction.suppressSilent,
      );
      expect(
        LockedNotificationPolicy.evaluate(
          isLocked: false,
          lockedNotificationsEnabled: true,
          kind: LockedNotificationKind.message,
          isVaultRestricted: false,
          sessionMode: 'decoy',
        ),
        LockedNotificationAction.deliverFull,
      );

      // Fail-closed: status kunci atau saklar null.
      expect(
        LockedNotificationPolicy.evaluate(
          isLocked: null,
          lockedNotificationsEnabled: null,
          kind: LockedNotificationKind.message,
          isVaultRestricted: true,
          sessionMode: 'decoy',
        ),
        LockedNotificationAction.suppressSilent,
      );
    });

    test('Pemeriksaan struktural: urutan evaluasi Dart & Kotlin selaras dan antrean SKDM terbaru-dulu', () {
      final policyDart = File('lib/core/services/locked_notification_policy.dart')
          .readAsStringSync();
      final nativeBridge = File(
        'android/app/src/main/kotlin/com/mekaar/mekaar_chat/AegisNativeBridge.kt',
      ).readAsStringSync();
      final msgManager = File(
        'android/app/src/main/kotlin/com/mekaar/mekaar_chat/MekaarMessageNotificationManager.kt',
      ).readAsStringSync();
      final skdmSvc = File('lib/data/services/group_key_distribution_service.dart')
          .readAsStringSync();
      final chatRepo =
          File('lib/data/repositories/chat_repository.dart').readAsStringSync();

      // Dart: isRoomMuted < effectiveLocked < decoy
      final dMute = policyDart.indexOf('if (isRoomMuted');
      final dLock = policyDart.indexOf('if (effectiveLocked)');
      final dDecoy = policyDart.indexOf("if (mode == 'decoy' && isVaultRestricted)");
      expect(dMute, greaterThan(0));
      expect(dLock, greaterThan(dMute));
      expect(dDecoy, greaterThan(dLock));

      // Kotlin: isRoomMuted < isAppLocked < decoy
      final kFn = nativeBridge.indexOf('fun shouldSuppressPush(');
      final kMute = nativeBridge.indexOf('isRoomMuted(context, roomId)', kFn);
      final kLock = nativeBridge.indexOf('if (isAppLocked(context))', kFn);
      final kDecoy = nativeBridge.indexOf('if (mode == "decoy")', kFn);
      expect(kMute, greaterThan(kFn));
      expect(kLock, greaterThan(kMute));
      expect(kDecoy, greaterThan(kLock));

      // Ringkasan native wajib memeriksa isAppLocked.
      expect(
        msgManager.contains('if (isAppLocked || nonVaultSummaries.isEmpty())'),
        isTrue,
      );

      // SKDM sync mengambil batch terbaru lebih dulu & ChatRepository memanggil resolveRpcUnreadCount.
      expect(
        skdmSvc.contains(".order('created_at', ascending: false)"),
        isTrue,
      );
      expect(chatRepo.contains('await resolveRpcUnreadCount('), isTrue);
    });
  });
}
