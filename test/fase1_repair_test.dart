import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/services/chat_request_coordination_service.dart';
import 'package:mekaar_chat/core/services/pseudo_pending_request_store.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/models/chat_request_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/block_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_request_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/screens/chat_requests_screen.dart';
import 'package:mekaar_chat/features/chat/screens/contact_qr_scan_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;

class _MemoryKvAdapter implements PendingRequestKeyValueAdapter {
  final Map<String, String> data;
  bool failOnWrite;

  _MemoryKvAdapter([Map<String, String>? initial, this.failOnWrite = false])
    : data = Map<String, String>.from(initial ?? {});

  @override
  Future<void> delete(String key) async => data.remove(key);

  @override
  Future<String?> read(String key) async => data[key];

  @override
  Future<void> write(String key, String value) async {
    if (failOnWrite) {
      throw Exception('Simulated secure write failure');
    }
    data[key] = value;
  }
}

class _StubAuthNotifier extends AuthNotifier {
  _StubAuthNotifier(AuthState initial)
    : super(AuthRepository(SupabaseService())) {
    state = initial;
  }
}

class _FakeChatRequestRepository extends ChatRequestRepository {
  final List<ChatRequest> incoming;
  final List<ChatRequest> outgoing;
  final List<String> cancelledIds = [];
  final bool failOutgoing;
  bool failSend = false;

  _FakeChatRequestRepository({
    List<ChatRequest>? incoming,
    List<ChatRequest>? outgoing,
    this.failOutgoing = false,
  }) : incoming = List<ChatRequest>.from(incoming ?? []),
       outgoing = List<ChatRequest>.from(outgoing ?? []),
       super(SupabaseService(), BlockRepository(SupabaseService()));

  @override
  Future<List<ChatRequest>> fetchIncomingRequests() async {
    return List<ChatRequest>.from(incoming);
  }

  @override
  Future<List<ChatRequest>> fetchOutgoingRequests() async {
    if (failOutgoing) throw Exception('Server outgoing failed');
    return List<ChatRequest>.from(outgoing);
  }

  @override
  Future<bool> hasActiveOutgoingPending(String receiverId) async {
    return outgoing.any((r) => r.receiverId == receiverId && r.isPending);
  }

  @override
  Future<ChatRequest> sendChatRequest({
    required String receiverId,
    required String invitationNote,
    bool viaQrCode = false,
  }) async {
    if (failSend) throw Exception('SocketException: Network unreachable');
    if (await hasActiveOutgoingPending(receiverId)) {
      throw const DuplicateChatRequestException();
    }
    final created = ChatRequest(
      id: 'real_${outgoing.length + 1}_$receiverId',
      senderId: 'me',
      receiverId: receiverId,
      invitationNote: invitationNote,
      status: 'pending',
      viaQrCode: viaQrCode,
      createdAt: DateTime.parse('2026-12-15T12:00:00Z'),
      updatedAt: DateTime.parse('2026-12-15T12:00:00Z'),
      receiverUsername: 'target_$receiverId',
    );
    outgoing.add(created);
    return created;
  }

  @override
  Future<void> cancelOutgoingRequest(String requestId) async {
    cancelledIds.add(requestId);
    outgoing.removeWhere((r) => r.id == requestId);
  }
}

void main() {
  final now = DateTime.parse('2026-12-15T10:00:00Z');
  final testUser = User(
    id: 'me',
    appMetadata: const {},
    userMetadata: const {},
    aud: 'authenticated',
    createdAt: now.toIso8601String(),
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Tugas 1 — Regresi & Interleaving Pending Semu', () {
    testWidgets(
      'pending_semu_tampil_di_daftar_terkirim_sama_dengan_sungguhan',
      (tester) async {
        final recentNow = DateTime.now().toUtc().subtract(
          const Duration(hours: 3),
        );
        final secure = _MemoryKvAdapter();
        final legacy = _MemoryKvAdapter();
        final store = PseudoPendingRequestStore(
          secureStorage: secure,
          legacyStorage: legacy,
        );

        await store.createPseudoPending(
          senderId: 'me',
          receiverId: 'u-vault',
          invitationNote: 'Halo dari guest untuk kontak vault.',
          receiverUsername: 'vault_user',
          now: recentNow.add(const Duration(hours: 1)),
        );
        // Pending semu akun lain di perangkat sama tidak boleh tampil
        await store.createPseudoPending(
          senderId: 'other-account',
          receiverId: 'u-vault-other',
          invitationNote: 'Milik akun lain di perangkat sama.',
          receiverUsername: 'other_account_target',
          now: recentNow.add(const Duration(hours: 2)),
        );

        final fakeRepo = _FakeChatRequestRepository(
          outgoing: [
            ChatRequest(
              id: 'real-out-1',
              senderId: 'me',
              receiverId: 'u-visible',
              invitationNote: 'Halo dari sungguhan.',
              status: 'pending',
              createdAt: recentNow,
              updatedAt: recentNow,
              receiverUsername: 'visible_user',
            ),
          ],
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith(
                (_) => _StubAuthNotifier(
                  AuthState(
                    unlockMode: AuthUnlockMode.decoy,
                    isPinSet: true,
                    user: testUser,
                  ),
                ),
              ),
              sessionVisibilityGateProvider.overrideWithValue(
                const SessionVisibilityGate(
                  isGuest: true,
                  isDuress: false,
                  vaultedUserIds: {'u-vault'},
                  vaultedRoomIds: {},
                ),
              ),
              pseudoPendingRequestStoreProvider.overrideWithValue(store),
              chatRequestRepositoryProvider.overrideWithValue(fakeRepo),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: const ChatRequestsScreen(),
            ),
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.text('Permintaan Chat'), findsOneWidget);
        expect(find.text('Terkirim'), findsOneWidget);
        expect(find.text('@vault_user'), findsOneWidget);
        expect(find.text('@visible_user'), findsOneWidget);
        expect(find.text('@other_account_target'), findsNothing);
        expect(find.text('Menunggu persetujuan'), findsNWidgets(2));
      },
    );

    testWidgets(
      'pending_semu_dapat_dibatalkan_dari_daftar_terkirim',
      (tester) async {
        final recentNow = DateTime.now().toUtc().subtract(
          const Duration(minutes: 5),
        );
        final store = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        await store.createPseudoPending(
          senderId: 'me',
          receiverId: 'u-vault',
          invitationNote: 'Undangan semu yang akan dibatalkan.',
          receiverUsername: 'vault_user',
          now: recentNow,
        );
        final fakeRepo = _FakeChatRequestRepository();

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith(
                (_) => _StubAuthNotifier(
                  AuthState(
                    unlockMode: AuthUnlockMode.decoy,
                    isPinSet: true,
                    user: testUser,
                  ),
                ),
              ),
              sessionVisibilityGateProvider.overrideWithValue(
                const SessionVisibilityGate(
                  isGuest: true,
                  isDuress: false,
                  vaultedUserIds: {'u-vault'},
                  vaultedRoomIds: {},
                ),
              ),
              pseudoPendingRequestStoreProvider.overrideWithValue(store),
              chatRequestRepositoryProvider.overrideWithValue(fakeRepo),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: const ChatRequestsScreen(),
            ),
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        await tester.tap(find.text('Batal'));
        await tester.pumpAndSettle();

        expect(find.text('Batalkan permintaan?'), findsOneWidget);
        expect(
          find.text('Permintaan ke @vault_user akan dibatalkan.'),
          findsOneWidget,
        );

        await tester.tap(find.text('Ya, Batalkan'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.text('Permintaan chat dibatalkan.'), findsOneWidget);
        expect(await store.listActive(senderId: 'me', now: recentNow), isEmpty);
      },
    );

    test(
      'pending_semu_menjadi_sungguhan_saat_kontak_ditampilkan',
      () async {
        final store = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        // QR pseudo + regular pseudo
        await store.createPseudoPending(
          senderId: 'me',
          receiverId: 'u-unvaulted-qr',
          invitationNote: 'Terhubung melalui QR Code',
          viaQrCode: true,
          receiverUsername: 'unvaulted_qr',
          now: now,
        );
        await store.createPseudoPending(
          senderId: 'me',
          receiverId: 'u-still-vaulted',
          invitationNote: 'Masih di vault tidak boleh dipromosikan.',
          receiverUsername: 'still_vaulted',
          now: now,
        );

        final fakeRepo = _FakeChatRequestRepository();
        const masterGate = SessionVisibilityGate(
          isGuest: false,
          isDuress: false,
          vaultedUserIds: {'u-still-vaulted'},
          vaultedRoomIds: {},
        );
        final coordinator = ChatRequestCoordinationService.fromRepository(
          gate: masterGate,
          pseudoStore: store,
          currentUserId: 'me',
          repository: fakeRepo,
        );

        final promoted = await coordinator.promoteEligiblePseudoRequests(
          onlyReceiverId: 'u-unvaulted-qr',
          now: now.add(const Duration(days: 1)),
        );

        expect(promoted, hasLength(1));
        expect(promoted.first.receiverId, 'u-unvaulted-qr');
        // Hasil promosi HARUS selalu pending, termasuk asal QR!
        expect(promoted.first.status, 'pending');
        expect(promoted.first.isAccepted, isFalse);
        expect(
          await store.hasActivePendingFor(
            'u-unvaulted-qr',
            senderId: 'me',
            now: now.add(const Duration(days: 1)),
          ),
          isFalse,
        );
        // Kontak yang masih vault tetap aman di store
        expect(
          await store.hasActivePendingFor(
            'u-still-vaulted',
            senderId: 'me',
            now: now.add(const Duration(days: 1)),
          ),
          isTrue,
        );
      },
    );

    test(
      'pending_semu_store_tidak_di_shared_preferences_polos',
      () async {
        final oldReq = ChatRequest(
          id: 'pseudo_1_u1',
          senderId: 'me',
          receiverId: 'u1',
          invitationNote: 'Catatan lama',
          status: 'pending',
          createdAt: now,
          updatedAt: now,
          receiverUsername: 'lama_user',
          receiverAvatarUrl: 'https://example.com/old.png',
        );
        final newerSecureReq = ChatRequest(
          id: 'pseudo_2_u1',
          senderId: 'me',
          receiverId: 'u1',
          invitationNote: 'Catatan lebih baru di secure',
          status: 'pending',
          createdAt: now.add(const Duration(hours: 2)),
          updatedAt: now.add(const Duration(hours: 2)),
          receiverUsername: 'baru_user',
          receiverAvatarUrl: 'https://example.com/new.png',
        );

        // 1. Jika tulis aman gagal, kunci polos TIDAK boleh terhapus
        final failingSecure = _MemoryKvAdapter({
          PseudoPendingRequestStore.storageKey: jsonEncode([
            newerSecureReq.toMap(),
          ]),
        }, true);
        final legacyPreserved = _MemoryKvAdapter({
          PseudoPendingRequestStore.legacyPrefKey: jsonEncode([oldReq.toMap()]),
        });
        final failingStore = PseudoPendingRequestStore(
          secureStorage: failingSecure,
          legacyStorage: legacyPreserved,
        );
        await expectLater(
          () => failingStore.listActive(senderId: 'me', now: now),
          throwsException,
        );
        expect(
          legacyPreserved.data.containsKey(
            PseudoPendingRequestStore.legacyPrefKey,
          ),
          isTrue,
        );

        // 2. Jika tulis aman berhasil, nilai lama digabung, dideduplikasi (terbaru menang),
        //    kunci polos dihapus, dan profil penerima terbaca kembali sesudah muat ulang
        final workingSecure = _MemoryKvAdapter({
          PseudoPendingRequestStore.storageKey: jsonEncode([
            newerSecureReq.toMap(),
          ]),
        });
        final workingLegacy = _MemoryKvAdapter({
          PseudoPendingRequestStore.legacyPrefKey: jsonEncode([oldReq.toMap()]),
        });
        final store1 = PseudoPendingRequestStore(
          secureStorage: workingSecure,
          legacyStorage: workingLegacy,
        );
        final active1 = await store1.listActive(senderId: 'me', now: now);
        expect(active1, hasLength(1));
        expect(active1.first.id, 'pseudo_2_u1');
        expect(
          workingLegacy.data.containsKey(
            PseudoPendingRequestStore.legacyPrefKey,
          ),
          isFalse,
        );
        expect(
          workingSecure.data.containsKey(PseudoPendingRequestStore.storageKey),
          isTrue,
        );

        // Simulasi aplikasi dimulai ulang: baca ulang dengan instance store baru
        final reloadedStore = PseudoPendingRequestStore(
          secureStorage: workingSecure,
          legacyStorage: _MemoryKvAdapter(),
        );
        final reloaded = await reloadedStore.listActive(
          senderId: 'me',
          now: now,
        );
        expect(reloaded, hasLength(1));
        expect(reloaded.first.receiverUsername, 'baru_user');
        expect(reloaded.first.receiverAvatarUrl, 'https://example.com/new.png');
      },
    );

    test(
      'interleaving_promosi_gagal_jaringan_dan_duplikasi_serta_batal_kedaluwarsa',
      () async {
        final store = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        await store.createPseudoPending(
          senderId: 'me',
          receiverId: 'u-net',
          invitationNote: 'Uji gagal jaringan lalu coba lagi.',
          receiverUsername: 'net_user',
          now: now,
        );

        final fakeRepo = _FakeChatRequestRepository()..failSend = true;
        const masterGate = SessionVisibilityGate(
          isGuest: false,
          isDuress: false,
          vaultedUserIds: {},
          vaultedRoomIds: {},
        );
        final coordinator = ChatRequestCoordinationService.fromRepository(
          gate: masterGate,
          pseudoStore: store,
          currentUserId: 'me',
          repository: fakeRepo,
        );

        // Gagal jaringan -> semu tetap ada, tidak melempar keluar
        final firstTry = await coordinator.promoteEligiblePseudoRequests(
          now: now.add(const Duration(hours: 1)),
        );
        expect(firstTry, isEmpty);
        expect(
          await store.hasActivePendingFor('u-net', senderId: 'me', now: now),
          isTrue,
        );

        // Jaringan pulih -> pemicu berikutnya berhasil
        fakeRepo.failSend = false;
        final secondTry = await coordinator.promoteEligiblePseudoRequests(
          now: now.add(const Duration(hours: 2)),
        );
        expect(secondTry, hasLength(1));
        expect(
          await store.hasActivePendingFor('u-net', senderId: 'me', now: now),
          isFalse,
        );

        // Promosi saat pending sungguhan ke penerima sama sudah ada -> semu hilang tanpa error duplikasi
        await store.createPseudoPending(
          senderId: 'me',
          receiverId: 'u-net',
          invitationNote: 'Semu sisa dari percobaan gagal hapus.',
          now: now,
        );
        final dedupTry = await coordinator.promoteEligiblePseudoRequests(
          now: now.add(const Duration(hours: 3)),
        );
        expect(dedupTry, isEmpty);
        expect(
          await store.hasActivePendingFor('u-net', senderId: 'me', now: now),
          isFalse,
        );

        // Batal semu sesudah kedaluwarsa 7 hari -> bersih tanpa error
        final expiredReq = await store.createPseudoPending(
          senderId: 'me',
          receiverId: 'u-exp',
          invitationNote: 'Akan kedaluwarsa sebelum dibatalkan.',
          now: now,
        );
        await store.cancelPseudoPending(
          expiredReq.id,
          senderId: 'me',
          now: now.add(const Duration(days: 8)),
        );
        expect(
          await store.listActive(
            senderId: 'me',
            now: now.add(const Duration(days: 8)),
          ),
          isEmpty,
        );
      },
    );

    test(
      'interleaving_duplikasi_lintas_sungguhan_dan_semu_ditolak_pesan_sama',
      () async {
        final store = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        final fakeRepo = _FakeChatRequestRepository(
          outgoing: [
            ChatRequest(
              id: 'real-hidden-1',
              senderId: 'me',
              receiverId: 'u-vault',
              invitationNote: 'Pending sungguhan sebelum masuk vault.',
              status: 'pending',
              createdAt: now,
              updatedAt: now,
            ),
          ],
        );

        const guestGate = SessionVisibilityGate(
          isGuest: true,
          isDuress: false,
          vaultedUserIds: {'u-vault'},
          vaultedRoomIds: {},
        );
        final guestCoordinator = ChatRequestCoordinationService.fromRepository(
          gate: guestGate,
          pseudoStore: store,
          currentUserId: 'me',
          repository: fakeRepo,
        );

        // Buat semu saat pending sungguhan tersembunyi ada -> ditolak pesan sama
        await expectLater(
          () => guestCoordinator.sendOrCreatePendingRequest(
            receiverId: 'u-vault',
            invitationNote: 'Mencoba mengirim ulang saat sudah ada real.',
            receiverUsername: 'vault_user',
            now: now,
          ),
          throwsA(
            predicate<Object>(
              (e) => e.toString().contains(
                PseudoPendingRequestStore.duplicatePendingError,
              ),
            ),
          ),
        );

        // Buat real saat semu aktif ada -> ditolak pesan sama
        await store.createPseudoPending(
          senderId: 'me',
          receiverId: 'u-pseudo-only',
          invitationNote: 'Pending semu aktif.',
          now: now,
        );
        const masterGate = SessionVisibilityGate(
          isGuest: false,
          isDuress: false,
          vaultedUserIds: {},
          vaultedRoomIds: {},
        );
        final masterCoordinator = ChatRequestCoordinationService.fromRepository(
          gate: masterGate,
          pseudoStore: store,
          currentUserId: 'me',
          repository: fakeRepo,
        );
        await expectLater(
          () => masterCoordinator.sendOrCreatePendingRequest(
            receiverId: 'u-pseudo-only',
            invitationNote: 'Mencoba kirim sungguhan saat semu masih ada.',
            receiverUsername: 'pseudo_user',
            now: now,
          ),
          throwsA(
            predicate<Object>(
              (e) => e.toString().contains(
                PseudoPendingRequestStore.duplicatePendingError,
              ),
            ),
          ),
        );
      },
    );

    testWidgets(
      'duress_kosong_dan_gagal_satu_sumber_menampilkan_error_coba_lagi',
      (tester) async {
        final recentNow = DateTime.now().toUtc().subtract(
          const Duration(minutes: 5),
        );
        final store = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        await store.createPseudoPending(
          senderId: 'me',
          receiverId: 'u-vault',
          invitationNote: 'Pending semu tidak boleh tampil di duress.',
          receiverUsername: 'vault_user',
          now: recentNow,
        );

        // 1. Guest: hanya non-vault
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith(
                (_) => _StubAuthNotifier(
                  AuthState(
                    unlockMode: AuthUnlockMode.decoy,
                    isPinSet: true,
                    user: testUser,
                  ),
                ),
              ),
              sessionVisibilityGateProvider.overrideWithValue(
                const SessionVisibilityGate(
                  isGuest: true,
                  isDuress: true,
                  vaultedUserIds: {'u-vault'},
                  vaultedRoomIds: {},
                ),
              ),
              pseudoPendingRequestStoreProvider.overrideWithValue(store),
              chatRequestRepositoryProvider.overrideWithValue(
                _FakeChatRequestRepository(),
              ),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: const ChatRequestsScreen(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.text('Tidak Ada Permintaan'), findsOneWidget);
        expect(find.text('@vault_user'), findsNothing);

        // 2. Satu sumber gagal dimuat -> tampilkan state gagal + Coba Lagi, bukan daftar parsial
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith(
                (_) => _StubAuthNotifier(
                  AuthState(
                    unlockMode: AuthUnlockMode.decoy,
                    isPinSet: true,
                    user: testUser,
                  ),
                ),
              ),
              sessionVisibilityGateProvider.overrideWithValue(
                const SessionVisibilityGate(
                  isGuest: true,
                  isDuress: false,
                  vaultedUserIds: {'u-vault'},
                  vaultedRoomIds: {},
                ),
              ),
              pseudoPendingRequestStoreProvider.overrideWithValue(store),
              chatRequestRepositoryProvider.overrideWithValue(
                _FakeChatRequestRepository(failOutgoing: true),
              ),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: const ChatRequestsScreen(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.text('Gagal Memuat Permintaan'), findsOneWidget);
        expect(find.text('Coba Lagi'), findsOneWidget);
        expect(find.text('@vault_user'), findsNothing);
      },
    );
  });

  group('Tugas 2 — QR Kontak Baru/Terlihat & Matriks QR', () {
    Future<void> pumpQrScannerAndTrigger(
      WidgetTester tester, {
      required bool isGuest,
      required PseudoPendingRequestStore store,
      required _FakeChatRequestRepository repo,
      required String targetUserId,
      required String targetUsername,
    }) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith(
              (_) => _StubAuthNotifier(
                AuthState(
                  unlockMode:
                      isGuest ? AuthUnlockMode.decoy : AuthUnlockMode.master,
                  isPinSet: true,
                  user: testUser,
                ),
              ),
            ),
            sessionVisibilityGateProvider.overrideWithValue(
              SessionVisibilityGate(
                isGuest: isGuest,
                isDuress: false,
                vaultedUserIds: const {'u-vault'},
                vaultedRoomIds: const {},
              ),
            ),
            pseudoPendingRequestStoreProvider.overrideWithValue(store),
            chatRequestRepositoryProvider.overrideWithValue(repo),
          ],
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: Scaffold(
              body: Builder(
                builder: (rootCtx) => ElevatedButton(
                  onPressed: () {
                    Navigator.of(rootCtx).push(
                      MaterialPageRoute<void>(
                        builder: (_) => Scaffold(
                          body: Consumer(
                            builder: (ctx, ref, _) => ElevatedButton(
                              onPressed: () =>
                                  ContactQrScanScreen.handleResolvedTargetScan(
                                    ctx,
                                    ref,
                                    targetUserId: targetUserId,
                                    targetUsername: targetUsername,
                                  ),
                              child: const Text('TriggerScan'),
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                  child: const Text('OpenScanner'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OpenScanner'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('TriggerScan'));
      await tester.pumpAndSettle();
    }

    testWidgets(
      'qr_kontak_baru_pending_bukan_accepted_tanpa_room',
      (tester) async {
        final store = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        final repo = _FakeChatRequestRepository();

        await pumpQrScannerAndTrigger(
          tester,
          isGuest: false,
          store: store,
          repo: repo,
          targetUserId: 'u-baru',
          targetUsername: 'kontak_baru',
        );

        // Pemindai tertutup, snackbar sukses seragam tampil
        expect(find.text('TriggerScan'), findsNothing);
        expect(
          find.text('Permintaan chat terkirim ke @kontak_baru. Menunggu persetujuan.'),
          findsOneWidget,
        );
        expect(repo.outgoing, hasLength(1));
        expect(repo.outgoing.first.status, 'pending');
        expect(repo.outgoing.first.isAccepted, isFalse);
        expect(repo.outgoing.first.viaQrCode, isTrue);
      },
    );

    testWidgets(
      'qr_kontak_terlihat_sama_dengan_qr_vault_guest',
      (tester) async {
        // 1. Kontak terlihat di guest -> pending sungguhan
        final store1 = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        final repo1 = _FakeChatRequestRepository();
        await pumpQrScannerAndTrigger(
          tester,
          isGuest: true,
          store: store1,
          repo: repo1,
          targetUserId: 'u-terlihat',
          targetUsername: 'sama_user',
        );
        expect(
          find.text('Permintaan chat terkirim ke @sama_user. Menunggu persetujuan.'),
          findsOneWidget,
        );
        expect(repo1.outgoing.single.status, 'pending');

        // 2. Kontak vault di guest -> pending semu dengan pesan sukses identik
        final store2 = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        final repo2 = _FakeChatRequestRepository();
        await pumpQrScannerAndTrigger(
          tester,
          isGuest: true,
          store: store2,
          repo: repo2,
          targetUserId: 'u-vault',
          targetUsername: 'sama_user',
        );
        expect(
          find.text('Permintaan chat terkirim ke @sama_user. Menunggu persetujuan.'),
          findsOneWidget,
        );
        final pseudoList = await store2.listActive(senderId: 'me');
        expect(pseudoList.single.status, 'pending');
      },
    );

    testWidgets(
      'matriks_qr_3x2_dan_duplikasi_serta_kegagalan_menutup_pemindai',
      (tester) async {
        final targets = [
          ('u-vault', 'vault_u'),
          ('u-baru', 'baru_u'),
          ('u-terlihat', 'terlihat_u'),
        ];

        for (final isGuest in [false, true]) {
          for (final target in targets) {
            final store = PseudoPendingRequestStore(
              secureStorage: _MemoryKvAdapter(),
              legacyStorage: _MemoryKvAdapter(),
            );
            final repo = _FakeChatRequestRepository();

            await pumpQrScannerAndTrigger(
              tester,
              isGuest: isGuest,
              store: store,
              repo: repo,
              targetUserId: target.$1,
              targetUsername: target.$2,
            );

            // Pemindai tertutup, snackbar sukses identik
            expect(find.text('TriggerScan'), findsNothing);
            expect(
              find.text(
                'Permintaan chat terkirim ke @${target.$2}. Menunggu persetujuan.',
              ),
              findsOneWidget,
            );

            // Pindai ulang target yang sama -> ditolak duplikasi dengan pesan persis & pemindai tertutup
            await pumpQrScannerAndTrigger(
              tester,
              isGuest: isGuest,
              store: store,
              repo: repo,
              targetUserId: target.$1,
              targetUsername: target.$2,
            );
            expect(find.text('TriggerScan'), findsNothing);
            expect(
              find.text(
                'Gagal mengirim undangan: Anda sudah mengirim permintaan chat sebelumnya. Tunggu persetujuan.',
              ),
              findsOneWidget,
            );
          }
        }

        // Kegagalan jaringan saat QR -> pemindai tertutup & snackbar gagal
        final failStore = PseudoPendingRequestStore(
          secureStorage: _MemoryKvAdapter(),
          legacyStorage: _MemoryKvAdapter(),
        );
        final failRepo = _FakeChatRequestRepository()..failSend = true;
        await pumpQrScannerAndTrigger(
          tester,
          isGuest: false,
          store: failStore,
          repo: failRepo,
          targetUserId: 'u-baru',
          targetUsername: 'baru_u',
        );
        expect(find.text('TriggerScan'), findsNothing);
        expect(
          find.textContaining('Gagal mengirim undangan:'),
          findsOneWidget,
        );
        expect(
          find.textContaining('Permintaan chat terkirim'),
          findsNothing,
        );
      },
    );
  });
}
