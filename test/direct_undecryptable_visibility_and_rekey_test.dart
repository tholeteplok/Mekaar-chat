import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/utils/e2ee_sentinel_presenter.dart';
import 'package:mekaar_chat/core/utils/group_resend_marker_resolver.dart';
import 'package:mekaar_chat/core/widgets/chat_bubble.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/chat/screens/chat_screen.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_message_list_view.dart';

Message _msg({
  required String id,
  required String roomId,
  required String senderId,
  required String content,
  required DateTime createdAt,
  DateTime? updatedAt,
  MessageType type = MessageType.text,
  String? replyToId,
  bool isEncrypted = true,
  int encryptionVersion = 1,
  bool isDeleted = false,
  bool isSilentDeleted = false,
  bool isControlEvent = false,
  bool isPermanentDecryptFailure = false,
}) {
  return Message(
    id: id,
    roomId: roomId,
    senderId: senderId,
    content: content,
    type: type,
    replyToId: replyToId,
    isEncrypted: isEncrypted,
    encryptionVersion: encryptionVersion,
    isDeleted: isDeleted,
    isSilentDeleted: isSilentDeleted,
    isControlEvent: isControlEvent,
    isPermanentDecryptFailure: isPermanentDecryptFailure,
    createdAt: createdAt,
    updatedAt: updatedAt ?? createdAt,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final t0 = DateTime.parse('2026-12-31T10:00:00Z');
  final t1 = DateTime.parse('2026-12-31T10:01:00Z');
  final t2 = DateTime.parse('2026-12-31T10:02:00Z');
  final t3 = DateTime.parse('2026-12-31T10:03:00Z');

  tearDown(() {
    E2eeService.instance.resetCacheForTest();
  });

  group('7 Tes Regresi Bernama — Pesan 1:1 Gagal Dekripsi & Rekey', () {
    test('direct_undecryptable_message_stays_visible_in_room_pool', () async {
      final repo = ChatRepository(SupabaseService());
      final ctrl = StreamController<List<Message>>.broadcast();
      final pool = <String, Message>{};
      final emitted = <List<Message>>[];
      final sub = ctrl.stream.listen(emitted.add);
      addTearDown(() async {
        await sub.cancel();
        await ctrl.close();
      });

      repo.markRoomHistoryMetadataKnownForTest('dm-1');
      repo.attachRoomPoolForTest(
        roomId: 'dm-1',
        controller: ctrl,
        pool: pool,
        peerUserId: 'bob',
      );

      final sentinel = _msg(
        id: 'm-fail-1',
        roomId: 'dm-1',
        senderId: 'bob',
        content: E2eeService.undecryptableSentinel,
        createdAt: t1,
        isPermanentDecryptFailure: true,
      );

      // Resolusi pool untuk sentinel 1:1: masuk pool, tidak dihapus, tidak dipersist.
      final res = ChatRepository.resolvePoolMessageUpdate(
        incoming: sentinel,
        existing: null,
        cachedPlaintext: null,
      );
      expect(res.shouldRemove, isFalse);
      expect(res.shouldPersist, isFalse);
      expect(res.messageToStore?.content, E2eeService.undecryptableSentinel);
      expect(res.messageToStore?.isPermanentDecryptFailure, isTrue);

      repo.ingestIncomingMessage(sentinel);
      await Future<void>.delayed(Duration.zero);

      expect(pool['m-fail-1'], isNotNull);
      expect(emitted.last.length, 1);
      expect(
        E2eeSentinelPresenter.humanTextFor(emitted.last.first.content),
        'Pesan tidak dapat dibaca',
      );

      // Unread jump menunjuk bubble sentinel (bukan null).
      final jump = findOldestVisibleUnreadMessage(
        messages: emitted.last,
        currentUserId: 'alice',
        entryLastReadAt: t0,
        isGroup: false,
        nowUtc: t3,
      );
      expect(jump?.id, 'm-fail-1');

      // Batch sentinel berikutnya tidak menghilangkan pesan dari pool.
      final secondSentinel = sentinel.copyWith(updatedAt: t2);
      final res2 = ChatRepository.resolvePoolMessageUpdate(
        incoming: secondSentinel,
        existing: pool['m-fail-1'],
        cachedPlaintext: null,
      );
      expect(res2.shouldRemove, isFalse);
      expect(res2.shouldPersist, isFalse);
      repo.ingestIncomingMessage(secondSentinel);
      await Future<void>.delayed(Duration.zero);
      expect(pool.containsKey('m-fail-1'), isTrue);
      expect(emitted.last.length, 1);
    });

    test('direct_undecryptable_sentinel_never_clobbers_valid_plaintext', () async {
      final repo = ChatRepository(SupabaseService());
      final ctrl = StreamController<List<Message>>.broadcast();
      final pool = <String, Message>{};
      final sub = ctrl.stream.listen((_) {});
      addTearDown(() async {
        await sub.cancel();
        await ctrl.close();
      });

      final plain = _msg(
        id: 'm-ok-1',
        roomId: 'dm-2',
        senderId: 'bob',
        content: 'Halo ini plaintext asli',
        createdAt: t1,
      );
      final sentinel = plain.copyWith(
        content: E2eeService.undecryptableSentinel,
        updatedAt: t2,
        isPermanentDecryptFailure: true,
      );

      repo.markRoomHistoryMetadataKnownForTest('dm-2');
      repo.attachRoomPoolForTest(
        roomId: 'dm-2',
        controller: ctrl,
        pool: pool,
        peerUserId: 'bob',
      );

      repo.ingestIncomingMessage(plain);
      final res = ChatRepository.resolvePoolMessageUpdate(
        incoming: sentinel,
        existing: plain,
        cachedPlaintext: plain.content,
      );
      expect(res.shouldRemove, isFalse);
      expect(res.shouldPersist, isFalse);
      expect(res.messageToStore, isNull);

      repo.ingestIncomingMessage(sentinel);
      await Future<void>.delayed(Duration.zero);
      expect(pool['m-ok-1']?.content, 'Halo ini plaintext asli');
      expect(pool['m-ok-1']?.isPermanentDecryptFailure, isFalse);

      // Bila pool kosong tapi cache RAM masih punya plaintext valid, pulihkan plaintext.
      final restored = ChatRepository.resolvePoolMessageUpdate(
        incoming: sentinel,
        existing: null,
        cachedPlaintext: plain.content,
      );
      expect(restored.shouldRemove, isFalse);
      expect(restored.shouldPersist, isFalse);
      expect(restored.messageToStore?.content, 'Halo ini plaintext asli');
      expect(restored.messageToStore?.isPermanentDecryptFailure, isFalse);
    });

    test('verified_key_change_invalidates_room_key_and_retries_direct_message', () async {
      final repo = ChatRepository(SupabaseService());
      final ctrl = StreamController<List<Message>>.broadcast();
      final pool = <String, Message>{};
      final syncCalls = <String>[];
      addTearDown(ctrl.close);

      final x25519 = X25519();
      final aliceKp = await x25519.newKeyPair();
      final bobOldKp = await x25519.newKeyPair();
      final bobNewKp = await x25519.newKeyPair();
      final bobOldPub = base64Encode((await bobOldKp.extractPublicKey()).bytes);
      final bobNewPub = base64Encode((await bobNewKp.extractPublicKey()).bytes);
      final bobOldFp = E2eeService.getPublicKeyFingerprint(bobOldPub);
      final bobNewFp = E2eeService.getPublicKeyFingerprint(bobNewPub);

      E2eeService.instance.currentUserIdOverrideForTest = 'alice';
      E2eeService.instance.identityOverrideForTest = aliceKp;
      E2eeService.instance.resolvePeerIdOverrideForTest = (_, _) async => 'bob';
      var currentBobPub = bobOldPub;
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async => (
        found: true,
        publicKeyB64: currentBobPub,
      );

      // Warm cache dengan kunci lama Bob.
      final envOld = await E2eeService.instance.encryptForRoom('dm-rekey', 'lama');
      expect(envOld, isNotNull);
      expect(
        E2eeService.instance.debugCachedPeerFingerprint('dm-rekey'),
        bobOldFp,
      );

      repo.attachRoomPoolForTest(
        roomId: 'dm-rekey',
        controller: ctrl,
        pool: pool,
        peerUserId: 'bob',
        syncCallback: ({bool forceResubscribe = false}) async {
          syncCalls.add('dm-rekey');
        },
      );

      // Bob mengganti kunci -> verifikasi memanggil invalidateDirectRoomKeyAndRetry.
      final genBefore = repo.debugRoomDecryptGeneration('dm-rekey');
      currentBobPub = bobNewPub;
      await repo.invalidateDirectRoomKeyAndRetry(
        roomId: 'dm-rekey',
        peerUserId: 'bob',
        refreshV2: false,
      );

      expect(E2eeService.instance.debugCachedPeerFingerprint('dm-rekey'), isNull);
      expect(repo.debugRoomDecryptGeneration('dm-rekey'), greaterThan(genBefore));
      expect(syncCalls, contains('dm-rekey'));

      // Enkripsi baru menggunakan kunci segar Bob (bukan kunci lama).
      final envNew = await E2eeService.instance.encryptForRoom('dm-rekey', 'baru');
      expect(envNew, isNotNull);
      expect(
        E2eeService.instance.debugCachedPeerFingerprint('dm-rekey'),
        bobNewFp,
      );
    });

    test('sender_rekeys_before_encrypt_after_peer_identity_change', () async {
      final x25519 = X25519();
      final aliceKp = await x25519.newKeyPair();
      final bobOldKp = await x25519.newKeyPair();
      final bobNewKp = await x25519.newKeyPair();
      final alicePub = base64Encode((await aliceKp.extractPublicKey()).bytes);
      final bobOldPub = base64Encode((await bobOldKp.extractPublicKey()).bytes);
      final bobNewPub = base64Encode((await bobNewKp.extractPublicKey()).bytes);

      // Alice mengirim ke kunci lama Bob terlebih dahulu.
      E2eeService.instance.currentUserIdOverrideForTest = 'alice';
      E2eeService.instance.identityOverrideForTest = aliceKp;
      E2eeService.instance.resolvePeerIdOverrideForTest = (_, _) async => 'bob';
      var liveBobPub = bobOldPub;
      var failFetch = false;
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async {
        if (failFetch) throw Exception('network_down');
        return (found: true, publicKeyB64: liveBobPub);
      };

      final firstEnv = await E2eeService.instance.encryptForRoom('dm-send', 'satu');
      expect(firstEnv, isNotNull);

      // Identitas Bob berubah di server tanpa manual invalidation pada Alice.
      liveBobPub = bobNewPub;
      final secondEnv = await E2eeService.instance.encryptForRoom('dm-send', 'dua');
      expect(secondEnv, isNotNull);
      expect(
        E2eeService.instance.debugCachedPeerFingerprint('dm-send'),
        E2eeService.getPublicKeyFingerprint(bobNewPub),
      );

      // Bob baru dapat mendekripsi pesan kedua.
      E2eeService.instance.resetCacheForTest();
      E2eeService.instance.currentUserIdOverrideForTest = 'bob';
      E2eeService.instance.identityOverrideForTest = bobNewKp;
      E2eeService.instance.resolvePeerIdOverrideForTest = (_, _) async => 'alice';
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async => (
        found: true,
        publicKeyB64: alicePub,
      );
      final dec = await E2eeService.instance.decryptForRoomDetailed(
        'dm-send',
        secondEnv!,
      );
      expect(dec.isUndecryptable, isFalse);
      expect(dec.content, 'dua');

      // Bila pesan lama (kunci lama) didekripsi Bob baru -> gagal permanen jujur.
      final oldDec = await E2eeService.instance.decryptForRoomDetailed(
        'dm-send',
        firstEnv!,
      );
      expect(oldDec.isUndecryptable, isTrue);
      expect(oldDec.isPermanentFailure, isTrue);

      // Kegagalan fetch kunci segar bersifat fail-closed (bukan plaintext / kunci lama).
      E2eeService.instance.resetCacheForTest();
      E2eeService.instance.currentUserIdOverrideForTest = 'alice';
      E2eeService.instance.identityOverrideForTest = aliceKp;
      E2eeService.instance.resolvePeerIdOverrideForTest = (_, _) async => 'bob';
      failFetch = true;
      E2eeService.instance.fetchPeerPublicKeyOverrideForTest = (_) async {
        if (failFetch) throw Exception('network_down');
        return (found: true, publicKeyB64: liveBobPub);
      };
      await expectLater(
        E2eeService.instance.encryptForRoom('dm-send', 'gagal'),
        throwsA(isA<E2eeUnavailableException>()),
      );
    });

    test('locked_pin_message_appears_after_unlock_as_plaintext_or_sentinel', () async {
      // Verifikasi kontrak: listener memeriksa ulang isLockScreenActive sesudah await dekripsi
      // dan ChatScreen menunda markRoomRead sampai representasi pesan tiba.
      final listenerSrc = File(
        'lib/features/chat/providers/message_notification_listener.dart',
      ).readAsStringSync();
      final decryptIdx = listenerSrc.indexOf('decryptAndHandleDirectMessage(');
      final postLockGuardIdx = listenerSrc.indexOf(
        '_ref.read(autoLockControllerProvider).isLockScreenActive',
        decryptIdx,
      );
      expect(postLockGuardIdx, greaterThan(decryptIdx));

      expect(
        shouldDeferInitialMarkRoomRead(
          hasStreamData: false,
          visibleMessages: null,
          hasUnreadExpectation: true,
        ),
        isTrue,
      );
      expect(
        shouldDeferInitialMarkRoomRead(
          hasStreamData: true,
          visibleMessages: const [],
          hasUnreadExpectation: true,
        ),
        isTrue,
      );
      expect(
        shouldDeferInitialMarkRoomRead(
          hasStreamData: true,
          visibleMessages: [
            _msg(
              id: 'm-sent',
              roomId: 'dm-lock',
              senderId: 'bob',
              content: E2eeService.undecryptableSentinel,
              createdAt: t1,
            ),
          ],
          hasUnreadExpectation: true,
        ),
        isFalse,
      );
    });

    test('guest_vault_direct_failure_never_ingests_or_shows', () {
      final listenerSrc = File(
        'lib/features/chat/providers/message_notification_listener.dart',
      ).readAsStringSync();
      final decryptIdx = listenerSrc.indexOf('decryptAndHandleDirectMessage(');
      final postGuestGuardIdx = listenerSrc.indexOf(
        'final isGuestNow = _ref.read(authProvider).isGuestActive;',
        decryptIdx,
      );
      final ingestIdx = listenerSrc.indexOf('ingestIncomingMessage(sentinelMsg)');
      expect(postGuestGuardIdx, greaterThan(decryptIdx));
      expect(ingestIdx, greaterThan(postGuestGuardIdx));
    });

    testWidgets('permanent_direct_failure_offers_resend_request', (tester) async {
      final original = _msg(
        id: 'dm-perm-1',
        roomId: 'dm-r',
        senderId: 'bob',
        content: E2eeService.undecryptableSentinel,
        createdAt: t1,
        isPermanentDecryptFailure: true,
      );
      final temporary = original.copyWith(
        id: 'dm-temp-1',
        isPermanentDecryptFailure: false,
      );
      final requestMsg = _msg(
        id: 'dm-req-1',
        roomId: 'dm-r',
        senderId: 'alice',
        content: GroupE2eeService.groupResendRequestText,
        replyToId: 'dm-perm-1',
        createdAt: t2,
        isEncrypted: false,
      );

      // Resolver bekerja untuk 1:1 (isGroup: false), menyaring bubble permintaan.
      final entries = ChatMessageListView.buildItemEntries(
        [original, requestMsg],
        const [],
        isGroup: false,
      );
      expect(entries.where((e) => e.message?.id == 'dm-req-1'), isEmpty);

      final markersRequester = GroupResendMarkerResolver.resolve(
        messages: [original, requestMsg],
        currentUserId: 'alice',
        isGroup: false,
      );
      expect(
        markersRequester['dm-perm-1']?.role,
        GroupResendMarkerRole.requesterPending,
      );

      final markersSender = GroupResendMarkerResolver.resolve(
        messages: [
          original.copyWith(content: 'Pesan rahasia Bob'),
          requestMsg,
        ],
        currentUserId: 'bob',
        isGroup: false,
      );
      expect(
        markersSender['dm-perm-1']?.role,
        GroupResendMarkerRole.senderActionable,
      );

      // Setelah pengirim asli mengirim ulang plaintext, penanda hilang.
      final resent = _msg(
        id: 'dm-resent-1',
        roomId: 'dm-r',
        senderId: 'bob',
        content: 'Pesan rahasia Bob',
        replyToId: 'dm-perm-1',
        createdAt: t3,
      );
      expect(
        GroupResendMarkerResolver.resolve(
          messages: [
            original.copyWith(content: 'Pesan rahasia Bob'),
            requestMsg,
            resent,
          ],
          currentUserId: 'bob',
          isGroup: false,
        ),
        isEmpty,
      );

      // UI ChatBubble: permanen masuk menampilkan aksi "Minta kirim ulang",
      // sementara gagal sementara TIDAK menampilkannya.
      Message? tapped;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  ChatBubble(
                    message: original,
                    isMe: false,
                    onRequestResend: (m) => tapped = m,
                  ),
                  ChatBubble(
                    message: temporary,
                    isMe: false,
                    onRequestResend: (m) => tapped = m,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      expect(find.text('Pesan tidak dapat dibaca'), findsNWidgets(2));
      expect(find.text('Minta kirim ulang'), findsOneWidget);
      await tester.tap(find.text('Minta kirim ulang'));
      expect(tapped?.id, 'dm-perm-1');
    });
  });

  group('Matriks Keputusan, Interleaving, & Kriteria Mesin', () {
    test('toJson Message tidak menyimpan field non-persisten isPermanentDecryptFailure', () {
      final m = _msg(
        id: 'np-1',
        roomId: 'r-1',
        senderId: 'bob',
        content: E2eeService.undecryptableSentinel,
        createdAt: t1,
        isPermanentDecryptFailure: true,
      );
      expect(m.toJson().containsKey('isPermanentDecryptFailure'), isFalse);
      expect(m.toJson().containsKey('is_permanent_decrypt_failure'), isFalse);
    });

    test('interleaving: metadata belum known -> buffer di pending, lalu tampil sesudah known', () {
      final repo = ChatRepository(SupabaseService());
      final ctrl = StreamController<List<Message>>.broadcast();
      final pool = <String, Message>{};
      addTearDown(ctrl.close);

      repo.attachRoomPoolForTest(
        roomId: 'dm-meta',
        controller: ctrl,
        pool: pool,
        peerUserId: 'bob',
      );
      final m = _msg(
        id: 'meta-1',
        roomId: 'dm-meta',
        senderId: 'bob',
        content: E2eeService.undecryptableSentinel,
        createdAt: t1,
      );
      // Metadata belum known -> tidak langsung masuk pool.
      repo.ingestIncomingMessage(m);
      expect(pool.containsKey('meta-1'), isFalse);

      // Sesudah metadata known -> masuk pool.
      repo.markRoomHistoryMetadataKnownForTest('dm-meta');
      repo.ingestIncomingMessage(m);
      expect(pool['meta-1']?.content, E2eeService.undecryptableSentinel);
    });

    test('urutan dan unread jump tetap benar untuk pesan gagal lalu pesan sukses', () {
      final failFirst = _msg(
        id: 'seq-1',
        roomId: 'dm-seq',
        senderId: 'bob',
        content: E2eeService.undecryptableSentinel,
        createdAt: t1,
        isPermanentDecryptFailure: true,
      );
      final okSecond = _msg(
        id: 'seq-2',
        roomId: 'dm-seq',
        senderId: 'bob',
        content: 'Pesan kedua terbaca',
        createdAt: t2,
      );
      final jump = findOldestVisibleUnreadMessage(
        messages: [failFirst, okSecond],
        currentUserId: 'alice',
        entryLastReadAt: t0,
        isGroup: false,
        nowUtc: t3,
      );
      expect(jump?.id, 'seq-1');
    });

    test('Kriteria mesin: tidak ada delete sentinel E2eeService di jalur cache/pagination/ensureMessageLoaded dan invalidasi punya pemanggil nyata', () {
      final repoSrc = File(
        'lib/data/repositories/chat_repository.dart',
      ).readAsStringSync();
      // Pastikan emitLocalCache & loadOlderMessages tidak menghapus pesan karena isUndecryptable.
      expect(
        RegExp(
          r'if \(E2eeService\.isUndecryptable\(lm\.content\) \|\|\s*GroupE2eeService\.isUndecryptable\(lm\.content\)\) \{\s*unawaited\(LocalMessageDatabase\.instance\.deleteMessage',
        ).hasMatch(repoSrc),
        isFalse,
      );

      final chatScreenSrc =
          File('lib/features/chat/screens/chat_screen.dart').readAsStringSync();
      final contactSrc = File(
        'lib/features/chat/screens/contact_settings_screen.dart',
      ).readAsStringSync();
      final recoverySrc = File(
        'lib/features/chat/services/group_key_recovery_coordinator.dart',
      ).readAsStringSync();

      expect(chatScreenSrc, contains('invalidateDirectRoomKeyAndRetry('));
      expect(contactSrc, contains('invalidateDirectRoomKeyAndRetry('));
      expect(recoverySrc, contains('invalidateDirectRoomKeyAndRetry('));
    });
  });
}
