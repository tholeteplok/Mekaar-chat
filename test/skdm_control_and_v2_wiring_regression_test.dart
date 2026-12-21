import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/group_skdm_models.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/data/services/system_control_payload_guard.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _StubSupabaseService extends SupabaseService {
  final String _uid;
  _StubSupabaseService([this._uid = 'user-v1']);

  @override
  String? get currentUserId => _uid;
}

Future<SenderKeyDistributionMessage> _makeSkdm({
  required String groupId,
  required String senderId,
  required GroupE2eeService senderCrypto,
  required int keyId,
}) async {
  final rec = await senderCrypto.generateSenderKey(groupId, keyId: keyId);
  return SenderKeyDistributionMessage(
    groupId: groupId,
    senderId: senderId,
    keyId: rec.keyId,
    counter: rec.counter,
    chainKey: rec.chainKey,
    signingPublicKeyBytes: rec.signingPublicKeyBytes,
    createdAt: rec.createdAt,
    signatureB64: base64Encode(List<int>.filled(64, keyId)),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const skdmPayload =
      '{"type":"group_skdm","payload":{"v":2,"gid":"grp-mix","sid":"admin-v2","kid":1,"ctr":0,"ck":"SECRET_CK_TEST","spk":"SPK_TEST","ts":"2026-12-21T06:00:00Z","sig":"SIG_TEST"}}';
  const skdmUnsupportedVersionPayload =
      '{"type":"group_skdm","payload":{"v":99,"gid":"grp-mix","sid":"admin-v2","kid":1,"ctr":0,"ck":"FUTURE_CK","spk":"SPK_TEST","ts":"2026-12-21T06:00:00Z","sig":"SIG_TEST"}}';
  const skReqPayload =
      '{"type":"group_sk_request","payload":{"gid":"grp-mix","rid":"user-v1","tid":"admin-v2","kid":1,"ts":"2026-12-21T06:00:00Z"}}';
  final fixedUtc = DateTime.parse('2026-12-21T06:00:00Z');

  setUpAll(() {
    sqfliteFfiInit();
  });

  group('Backport v1 — Detektor, Purge, & Regresi SKDM', () {
    test('skdm_grup_campuran_v1_v2_tidak_tampil', () {
      expect(
        SystemControlPayloadGuard.isInternalControlPayload(skdmPayload),
        isTrue,
      );
      expect(
        SystemControlPayloadGuard.isInternalControlPayload(skReqPayload),
        isTrue,
      );
      expect(
        SystemControlPayloadGuard.isInternalControlPayload(
          skdmUnsupportedVersionPayload,
        ),
        isTrue,
      );
      expect(
        SystemControlPayloadGuard.isSystemControlMessage(
          type: MessageType.system,
          content: skdmPayload,
        ),
        isTrue,
      );
      expect(
        SystemControlPayloadGuard.isSystemControlRaw(
          msgType: 'system',
          content: skReqPayload,
        ),
        isTrue,
      );
      // Pesan sistem sah tetap tampil.
      expect(
        SystemControlPayloadGuard.isSystemControlMessage(
          type: MessageType.system,
          content: 'Budi bergabung ke grup',
        ),
        isFalse,
      );
      // Pesan teks biasa yang menyebut JSON SKDM bukan payload kontrol sistem.
      expect(
        SystemControlPayloadGuard.isSystemControlMessage(
          type: MessageType.text,
          content: skdmPayload,
        ),
        isFalse,
      );
      // FTS / pencarian tidak pernah mengindeks MessageType.system.
      final systemMsg = Message(
        id: 'sys-skdm-1',
        roomId: 'room-1',
        senderId: 'admin-v2',
        content: skdmPayload,
        type: MessageType.system,
        createdAt: fixedUtc,
        updatedAt: fixedUtc,
      );
      expect(systemMsg.searchableText, isNull);
    });

    test('Matriks payload kontrol: valid, verifikasi gagal, membership belum sinkron, versi tak didukung, handler error, milik sendiri', () async {
      final repo = ChatRepository(_StubSupabaseService('user-v1'));
      final hiddenIds = <String>[];
      final retriedRooms = <String>[];
      var handlerCalls = 0;

      repo.hideMessageOverrideForTest = (id, {roomId}) async {
        hiddenIds.add(id);
      };
      repo.retryGroupTriggerOverrideForTest = (roomId) {
        retriedRooms.add(roomId);
      };

      Future<void> verifyCase({
        required String id,
        required String senderId,
        required String plaintext,
        required bool shouldCallHandler,
        required bool handlerResult,
        bool handlerThrows = false,
      }) async {
        handlerCalls = 0;
        repo.decryptDirectOverrideForTest = (_, _) async => plaintext;
        repo.controlHandlerOverrideForTest = ({
          required senderId,
          required currentUserId,
          required rawContent,
        }) async {
          handlerCalls++;
          if (handlerThrows) throw StateError('handler boom');
          return handlerResult;
        };

        final msg = Message(
          id: id,
          roomId: 'direct-1',
          senderId: senderId,
          content: 'enc:$id',
          type: MessageType.system,
          isEncrypted: true,
          createdAt: fixedUtc,
          updatedAt: fixedUtc,
        );

        final res = await repo.decryptAndHandleDirectMessage(
          roomId: 'direct-1',
          msg: msg,
          currentUserId: 'user-v1',
        );
        expect(res.isControl, isTrue, reason: 'Kasus $id wajib terdeteksi kontrol');
        expect(res.content, isEmpty, reason: 'Kasus $id tidak boleh membawa plaintext');
        expect(handlerCalls, shouldCallHandler ? 1 : 0, reason: 'Kasus $id');
        if (handlerThrows) {
          // T1: Kegagalan sementara (exception) tidak boleh disembunyikan permanen agar bisa retry.
          expect(
            hiddenIds.contains(id),
            isFalse,
            reason: 'Kasus transient $id tidak boleh disembunyikan permanen',
          );
        } else {
          expect(hiddenIds, contains(id), reason: 'Kasus $id wajib disembunyikan');
        }

        // resolveLastMessageText juga tidak boleh membocorkan preview.
        final preview = await repo.resolveLastMessageText(
          roomId: 'direct-1',
          isGroup: false,
          contentSource: msg,
          localMsg: null,
          isUnreadFromOther: true,
        );
        expect(preview, 'Mulai percakapan...', reason: 'Preview kasus $id');
        expect(preview.contains('group_skdm'), isFalse);
        expect(preview.contains('SECRET_CK_TEST'), isFalse);
      }

      // 1. Valid
      await verifyCase(
        id: 'case-valid',
        senderId: 'admin-v2',
        plaintext: skdmPayload,
        shouldCallHandler: true,
        handlerResult: true,
      );
      expect(retriedRooms, equals(['direct-1']));

      // 2. Verifikasi gagal (handler false)
      await verifyCase(
        id: 'case-bad-sig',
        senderId: 'admin-v2',
        plaintext: skdmPayload,
        shouldCallHandler: true,
        handlerResult: false,
      );

      // 3. Membership belum sinkron (handler false)
      await verifyCase(
        id: 'case-no-member',
        senderId: 'admin-v2',
        plaintext: skReqPayload,
        shouldCallHandler: true,
        handlerResult: false,
      );

      // 4. Versi tak didukung (v: 99, handler false)
      await verifyCase(
        id: 'case-bad-ver',
        senderId: 'admin-v2',
        plaintext: skdmUnsupportedVersionPayload,
        shouldCallHandler: true,
        handlerResult: false,
      );

      // 5. Handler error (throw)
      await verifyCase(
        id: 'case-handler-error',
        senderId: 'admin-v2',
        plaintext: skdmPayload,
        shouldCallHandler: true,
        handlerResult: false,
        handlerThrows: true,
      );

      // 6. Milik sendiri (senderId == currentUserId -> handler tidak dipanggil, tetap disembunyikan)
      await verifyCase(
        id: 'case-self',
        senderId: 'user-v1',
        plaintext: skdmPayload,
        shouldCallHandler: false,
        handlerResult: false,
      );

      // Tidak ada retry tambahan dari kasus gagal/self.
      expect(retriedRooms.length, 1);
      // Cache RAM bersih dari seluruh ID kontrol.
      for (final id in hiddenIds) {
        expect(repo.decryptedContentCache.containsKey(id), isFalse);
      }
    });

    test('Tugas 4: purgeLegacyControlMessagesOnDb menghapus SKDM/SKReq lama + FTS secara idempoten dan menjaga pesan sistem sah', () async {
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: 9,
          onCreate: (database, _) async {
            await database.execute('''
              CREATE TABLE local_messages (
                id TEXT PRIMARY KEY,
                room_id TEXT NOT NULL,
                msg_type TEXT NOT NULL,
                content TEXT NOT NULL
              )
            ''');
            await database.execute('''
              CREATE TABLE local_messages_fts_map (
                msg_id TEXT PRIMARY KEY,
                room_id TEXT NOT NULL,
                fts_rowid INTEGER NOT NULL
              )
            ''');
          },
        ),
      );
      addTearDown(db.close);

      var hasFts5 = false;
      try {
        await db.execute('''
          CREATE VIRTUAL TABLE local_messages_fts USING fts5(
            body,
            msg_id UNINDEXED,
            room_id UNINDEXED
          )
        ''');
        hasFts5 = true;
      } catch (_) {
        hasFts5 = false;
      }

      await db.insert('local_messages', {
        'id': 'legacy-skdm',
        'room_id': 'r1',
        'msg_type': 'system',
        'content': skdmPayload,
      });
      await db.insert('local_messages', {
        'id': 'legacy-skreq',
        'room_id': 'r1',
        'msg_type': 'system',
        'content': skReqPayload,
      });
      await db.insert('local_messages', {
        'id': 'legit-system',
        'room_id': 'r1',
        'msg_type': 'system',
        'content': 'Ani bergabung ke grup',
      });
      await db.insert('local_messages', {
        'id': 'normal-text',
        'room_id': 'r1',
        'msg_type': 'text',
        'content': 'Halo dunia',
      });

      if (hasFts5) {
        final rowid = await db.insert('local_messages_fts', {
          'body': skdmPayload,
          'msg_id': 'legacy-skdm',
          'room_id': 'r1',
        });
        await db.insert('local_messages_fts_map', {
          'msg_id': 'legacy-skdm',
          'room_id': 'r1',
          'fts_rowid': rowid,
        });
      }

      final deletedFirst = await LocalMessageDatabase.instance
          .purgeLegacyControlMessagesOnDb(db, ftsAvailable: hasFts5);
      expect(deletedFirst, 2);

      final remaining = await db.query('local_messages', orderBy: 'id ASC');
      expect(
        remaining.map((r) => r['id']).toList(),
        equals(['legit-system', 'normal-text']),
      );

      if (hasFts5) {
        final ftsHits = await db.rawQuery(
          "SELECT msg_id FROM local_messages_fts WHERE local_messages_fts MATCH 'group_skdm'",
        );
        expect(ftsHits, isEmpty);
      }

      // Idempoten: pemanggilan kedua menghapus 0 baris.
      final deletedSecond = await LocalMessageDatabase.instance
          .purgeLegacyControlMessagesOnDb(db, ftsAvailable: hasFts5);
      expect(deletedSecond, 0);
    });

    test('Interleaving idempoten: SKDM sama dari listener, batch riwayat, dan sync pending diproses tepat sekali', () async {
      final repo = ChatRepository(_StubSupabaseService('user-v1'));
      var handlerCalls = 0;
      var retryCalls = 0;

      repo.decryptDirectOverrideForTest = (_, _) async => skdmPayload;
      repo.hideMessageOverrideForTest = (_, {roomId}) async {};
      repo.retryGroupTriggerOverrideForTest = (_) => retryCalls++;
      repo.controlHandlerOverrideForTest = ({
        required senderId,
        required currentUserId,
        required rawContent,
      }) async {
        handlerCalls++;
        return true;
      };

      final skdmMsg = Message(
        id: 'skdm-interleave-1',
        roomId: 'direct-1',
        senderId: 'admin-v2',
        content: 'enc:skdm-interleave-1',
        type: MessageType.system,
        isEncrypted: true,
        createdAt: fixedUtc,
        updatedAt: fixedUtc,
      );

      // Jalur 1: listener, Jalur 2: batch riwayat, Jalur 3: sync pending
      final results = await Future.wait([
        repo.decryptAndHandleDirectMessage(roomId: 'direct-1', msg: skdmMsg),
        repo.decryptAndHandleDirectMessage(roomId: 'direct-1', msg: skdmMsg),
        repo.decryptAndHandleDirectMessage(roomId: 'direct-1', msg: skdmMsg),
      ]);

      expect(results.every((r) => r.isControl), isTrue);
      expect(handlerCalls, 1);
      expect(retryCalls, 1);
    });

    test('Matriks 5 skenario migrasi mulus v1/v2 (dua arah, offline-online, buka 1:1 awal, upgrade v1->v2)', () async {
      final ed25519 = Ed25519();
      final adminV2Crypto = GroupE2eeService(
        store: InMemorySenderKeyStore(),
        initialIdentityKeyPair: await ed25519.newKeyPair(),
      );
      final memberV1Crypto = GroupE2eeService(
        store: InMemorySenderKeyStore(),
        initialIdentityKeyPair: await ed25519.newKeyPair(),
      );
      const groupId = 'grp-migration-matrix';

      // Skenario 1: Admin v2 + anggota v1 (SKDM dua arah, chat grup dua arah, 0 kontrol tampil)
      final adminSkdm = await _makeSkdm(
        groupId: groupId,
        senderId: 'admin-v2',
        senderCrypto: adminV2Crypto,
        keyId: 1,
      );
      final memberSkdm = await _makeSkdm(
        groupId: groupId,
        senderId: 'member-v1',
        senderCrypto: memberV1Crypto,
        keyId: 1,
      );

      final skdmAdminToV1 = jsonEncode({
        'type': 'group_skdm',
        'payload': adminSkdm.toJson(),
      });
      final skdmV1ToAdmin = jsonEncode({
        'type': 'group_skdm',
        'payload': memberSkdm.toJson(),
      });
      expect(SystemControlPayloadGuard.isInternalControlPayload(skdmAdminToV1), isTrue);
      expect(SystemControlPayloadGuard.isInternalControlPayload(skdmV1ToAdmin), isTrue);

      await memberV1Crypto.registerSenderKeyState(
        groupId: groupId,
        senderId: 'admin-v2',
        keyId: adminSkdm.keyId,
        chainKey: adminSkdm.chainKey,
        signingPublicKeyBytes: adminSkdm.signingPublicKeyBytes,
        counter: adminSkdm.counter,
      );
      await adminV2Crypto.registerSenderKeyState(
        groupId: groupId,
        senderId: 'member-v1',
        keyId: memberSkdm.keyId,
        chainKey: memberSkdm.chainKey,
        signingPublicKeyBytes: memberSkdm.signingPublicKeyBytes,
        counter: memberSkdm.counter,
      );

      final envFromV2 = await adminV2Crypto.encryptGroupMessage(
        groupId: groupId,
        senderId: 'admin-v2',
        plaintext: 'Halo dari Admin v2',
      );
      final plainAtV1 = await memberV1Crypto.decryptGroupMessage(
        groupId: groupId,
        senderId: 'admin-v2',
        envelopeJson: envFromV2.toJsonString(),
      );
      expect(plainAtV1, 'Halo dari Admin v2');

      final envFromV1 = await memberV1Crypto.encryptGroupMessage(
        groupId: groupId,
        senderId: 'member-v1',
        plaintext: 'Halo balik dari Anggota v1',
      );
      final plainAtV2 = await adminV2Crypto.decryptGroupMessage(
        groupId: groupId,
        senderId: 'member-v1',
        envelopeJson: envFromV1.toJsonString(),
      );
      expect(plainAtV2, 'Halo balik dari Anggota v1');

      // Skenario 2: Admin v1 + anggota v2 (arah sebaliknya, chat grup dua arah, 0 kontrol tampil)
      const revGroupId = 'grp-migration-rev';
      final adminV1Skdm = await _makeSkdm(
        groupId: revGroupId,
        senderId: 'admin-v1',
        senderCrypto: memberV1Crypto,
        keyId: 1,
      );
      final revSkdmJson = jsonEncode({
        'type': 'group_skdm',
        'payload': adminV1Skdm.toJson(),
      });
      expect(SystemControlPayloadGuard.isInternalControlPayload(revSkdmJson), isTrue);
      await adminV2Crypto.registerSenderKeyState(
        groupId: revGroupId,
        senderId: 'admin-v1',
        keyId: adminV1Skdm.keyId,
        chainKey: adminV1Skdm.chainKey,
        signingPublicKeyBytes: adminV1Skdm.signingPublicKeyBytes,
        counter: adminV1Skdm.counter,
      );
      final revEnv = await memberV1Crypto.encryptGroupMessage(
        groupId: revGroupId,
        senderId: 'admin-v1',
        plaintext: 'Pesan dari Admin v1 ke Anggota v2',
      );
      expect(
        await adminV2Crypto.decryptGroupMessage(
          groupId: revGroupId,
          senderId: 'admin-v1',
          envelopeJson: revEnv.toJsonString(),
        ),
        'Pesan dari Admin v1 ke Anggota v2',
      );

      // Skenario 3: Anggota v1 offline saat SKDM dikirim, online belakangan -> SKDM dipanen diam-diam
      final offlineRepo = ChatRepository(_StubSupabaseService('member-v1'));
      final offlineHidden = <String>[];
      var offlineRetry = 0;
      offlineRepo.decryptDirectOverrideForTest = (_, _) async => skdmAdminToV1;
      offlineRepo.hideMessageOverrideForTest = (id, {roomId}) async {
        offlineHidden.add(id);
      };
      offlineRepo.retryGroupTriggerOverrideForTest = (_) => offlineRetry++;
      offlineRepo.controlHandlerOverrideForTest = ({
        required senderId,
        required currentUserId,
        required rawContent,
      }) async =>
          true;

      final offlineSkdmMsg = Message(
        id: 'skdm-offline-1',
        roomId: 'direct-v2-v1',
        senderId: 'admin-v2',
        content: 'enc:offline',
        type: MessageType.system,
        isEncrypted: true,
        createdAt: fixedUtc,
        updatedAt: fixedUtc,
      );
      final syncRes = await offlineRepo.decryptAndHandleDirectMessage(
        roomId: 'direct-v2-v1',
        msg: offlineSkdmMsg,
      );
      expect(syncRes.isControl, isTrue);
      expect(syncRes.handledByControl, isTrue);
      expect(offlineHidden, contains('skdm-offline-1'));
      expect(offlineRetry, 1);

      // Skenario 4: Anggota v1 buka room 1:1 pengirim sebelum sync pending selesai -> tetap 0 bubble & preview bersih
      final directPreview = await offlineRepo.resolveLastMessageText(
        roomId: 'direct-v2-v1',
        isGroup: false,
        contentSource: offlineSkdmMsg,
        localMsg: null,
        isUnreadFromOther: true,
      );
      expect(directPreview, 'Mulai percakapan...');

      // Skenario 5: Upgrade v1 -> v2 di tengah grup berjalan (cache dibersihkan & SKDM lama tidak pernah muncul kembali)
      offlineRepo.ingestIncomingMessage(
        offlineSkdmMsg.copyWith(content: skdmAdminToV1),
      );
      expect(offlineRepo.decryptedContentCache.containsKey('skdm-offline-1'), isFalse);
      offlineRepo.clearSessionCaches();
      expect(offlineRepo.decryptedContentCache, isEmpty);
    });

    test('Pemeriksaan struktural: semua jalur dekripsi 1:1 memakai guard dan tidak ada artefak v2 bocor ke development', () {
      final chatRepoSrc = File('lib/data/repositories/chat_repository.dart').readAsStringSync();
      final listenerSrc = File('lib/features/chat/providers/message_notification_listener.dart').readAsStringSync();
      final skdmSrc = File('lib/data/services/group_key_distribution_service.dart').readAsStringSync();

      expect(chatRepoSrc.contains('SystemControlPayloadGuard'), isTrue);
      expect(chatRepoSrc.contains('decryptAndHandleDirectMessage'), isTrue);
      expect(listenerSrc.contains('SystemControlPayloadGuard'), isTrue);
      expect(listenerSrc.contains('decryptAndHandleDirectMessage'), isTrue);
      expect(skdmSrc.contains('decryptAndHandleDirectMessage'), isTrue);

      // Pastikan tidak ada artefak v2 terbawa ke development.
      for (final src in [chatRepoSrc, listenerSrc, skdmSrc]) {
        expect(src.contains('is_control_event'), isFalse);
        expect(src.contains('isControlEvent'), isFalse);
        expect(src.contains('ProtocolV2Service'), isFalse);
        expect(src.contains('ENABLE_PROTOCOL_V2'), isFalse);
      }
    });
  });
}
