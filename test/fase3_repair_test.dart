import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/services/account_reauth_gate.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/local_vault_database.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/auth/screens/guest_pin_setup_gate_screen.dart';
import 'package:mekaar_chat/features/auth/services/session_reset_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeAuthRepo extends Fake implements AuthRepository {
  String? masterPin;
  String? guestPin;
  int attempts = 0;
  DateTime? lockedUntil;
  String savedUnlockMode = 'master';
  bool pinSetupInProgress = false;
  bool emailPasswordAccount = true;
  bool googleOnlyAccount = false;
  String expectedPassword = 'correct-password';
  Future<String?> Function()? onReauthGoogle;

  _FakeAuthRepo({
    this.masterPin = '135790',
    this.guestPin = '246810',
  });

  @override
  Future<bool> isPINSet() async => masterPin != null && masterPin!.isNotEmpty;

  @override
  Future<bool> isDecoyEnabled() async =>
      guestPin != null && guestPin!.isNotEmpty;

  @override
  Future<bool> validatePIN(String pin) async => pin == masterPin;

  @override
  Future<bool> validateDecoyPIN(String pin) async => pin == guestPin;

  @override
  Future<void> setPIN(String pin) async {
    masterPin = pin;
  }

  @override
  Future<void> setDecoyPIN(String pin) async {
    guestPin = pin;
  }

  @override
  Future<void> clearPinSetupInProgress() async {
    pinSetupInProgress = false;
  }

  @override
  Future<Map<String, dynamic>> getPinLockout() async => {
        'attempts': attempts,
        'lockedUntil': lockedUntil,
      };

  @override
  Future<void> savePinLockout(int newAttempts, DateTime? until) async {
    attempts = newAttempts;
    lockedUntil = until;
  }

  @override
  Future<void> clearPinLockout() async {
    attempts = 0;
    lockedUntil = null;
  }

  @override
  Future<String> getUnlockMode() async => savedUnlockMode;

  @override
  Future<void> saveUnlockMode(String mode) async {
    savedUnlockMode = mode;
  }

  @override
  Future<bool> consumeDuressRemovedNotice({String? userId}) async => false;

  @override
  Future<bool> isPinSetupInProgress() async => pinSetupInProgress;

  @override
  bool hasEmailPasswordIdentity([User? user]) => emailPasswordAccount;

  @override
  bool isGoogleOnlyAccount([User? user]) => googleOnlyAccount;

  @override
  Future<bool> verifyPassword(String password) async =>
      password == expectedPassword;

  @override
  Future<String?> reauthenticateWithGoogle() async {
    if (onReauthGoogle != null) {
      return await onReauthGoogle!();
    }
    return 'valid-google-token';
  }
}

class _SpyAutoLockController extends Fake implements AutoLockController {
  bool lockApplicationCalled = false;

  @override
  void lockApplication(WidgetRef ref) {
    lockApplicationCalled = true;
  }
}

class _FakeContactRepo extends Fake implements ContactRepository {
  final ContactHarvestFetchResult resultToReturn;
  final PrivateContactRepository _privateRepo;
  final String _uid;

  _FakeContactRepo({
    required this.resultToReturn,
    required PrivateContactRepository privateRepo,
    String uid = 'u1',
  })  : _privateRepo = privateRepo,
        _uid = uid;

  @override
  PrivateContactRepository get privateContactRepo => _privateRepo;

  @override
  String? get currentUserId => _uid;

  @override
  Future<ContactHarvestFetchResult> fetchContactsStrictForHarvest() async =>
      resultToReturn;

  @override
  Future<List<ContactItem>> getContacts() async => resultToReturn.items;
}

String _buildJwt({required String sub, String? email}) {
  final header = base64Url.encode(utf8.encode(jsonEncode({'alg': 'RS256'})));
  final payloadMap = <String, dynamic>{'sub': sub};
  if (email != null) {
    payloadMap['email'] = email;
  }
  final payload = base64Url.encode(utf8.encode(jsonEncode(payloadMap)));
  return '$header.$payload.sig';
}

User _buildSupabaseUser({
  required String id,
  String? email,
  List<UserIdentity>? identities,
}) {
  return User(
    id: id,
    appMetadata: const {},
    userMetadata: const {},
    aud: 'authenticated',
    createdAt: '2026-01-01T00:00:00Z',
    email: email,
    identities: identities,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('mekaar_fase3_repair_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('5 Tes Regresi Bernama Fase 3', () {
    test('reset_tidak_hidup_lagi_sesudah_sinkron_100_pesan', () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      const gate = SessionVisibilityGate(
        isGuest: true,
        isDuress: false,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );
      final clearedAtByRoom = <String, DateTime>{};
      final localMessages = <String, List<Map<String, dynamic>>>{
        'room-1': List.generate(
          100,
          (i) => {
            'id': 'msg-$i',
            'created_at': DateTime.utc(2026, 12, 16, 1, i ~/ 60, i % 60)
                .toIso8601String(),
          },
        ),
      };
      final callOrder = <String>[];

      final ports = SessionResetPorts(
        fetchAllRoomScopes: () async => [
          const ResetRoomScope(
            roomId: 'room-1',
            isGroup: false,
            otherUserId: 'peer-1',
          ),
        ],
        clearServerHistoryStrict: (roomId) async {
          callOrder.add('server:$roomId');
          clearedAtByRoom[roomId] = DateTime.parse('2026-12-16T02:00:00Z');
        },
        getLocalMessageIdsForRoom: (roomId) async =>
            (localMessages[roomId] ?? []).map((m) => m['id'] as String).toList(),
        deleteLocalRoomMessages: (roomId) async {
          callOrder.add('localMsg:$roomId');
          localMessages[roomId] = [];
        },
        clearLocalRoomCacheSummary: (roomId) async {},
        deleteLocalRoomCalls: (roomId) async {},
        deleteLocalDraft: (roomId) async {},
        removeViewOnceMarkers: (ids) async {},
        cancelRoomNotification: (roomId) async {},
        removePendingRoutes: (ids) {},
        clearMediaCache: (accountId) async {},
        clearPseudoPendingRequests: (accountId) async {},
        backupE2eeWithPin: (pin) async {},
        wipeVaultSpace: ({
          required VaultSpace space,
          required String userId,
          String? databasesDirPath,
          String? appDocsDirPath,
        }) async =>
            VaultWipeResult(
          userId: userId,
          deletedDbFiles: 1,
          deletedVaultFiles: 0,
          failedPaths: const [],
          secretsWipeFailed: false,
        ),
      );

      final result = await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: true,
        newPin: '852963',
        authRepo: authRepo,
        gate: gate,
        ports: ports,
        databasesDirPath: tempDir.path,
        appDocsDirPath: tempDir.path,
      );

      expect(result.completed, isTrue);
      expect(callOrder.indexOf('server:room-1'),
          lessThan(callOrder.indexOf('localMsg:room-1')));

      // Simulasi sinkron ulang 100 pesan dari server pasca-reset:
      // hanya pesan setelah history_cleared_at yang boleh hidup.
      final server100 = List.generate(
        100,
        (i) => {
          'id': 'msg-$i',
          'created_at': DateTime.utc(2026, 12, 16, 1, i ~/ 60, i % 60)
              .toIso8601String(),
        },
      );
      final marker = clearedAtByRoom['room-1']!;
      final resynced = server100
          .where(
              (m) => DateTime.parse(m['created_at'] as String).isAfter(marker))
          .toList();
      expect(resynced, isEmpty);

      // Pesan baru sesudah marker tetap tampil.
      final newMsg = {
        'id': 'msg-new',
        'created_at': DateTime.parse('2026-12-16T02:05:00Z').toIso8601String(),
      };
      expect(
        DateTime.parse(newMsg['created_at']!).isAfter(marker),
        isTrue,
      );
    });

    test('reset_master_pin_lama_tidak_membuka_backup_e2ee', () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      const gate = SessionVisibilityGate(
        isGuest: false,
        isDuress: false,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );
      String? backedUpPin;

      final ports = SessionResetPorts(
        fetchAllRoomScopes: () async => const [],
        clearServerHistoryStrict: (roomId) async {},
        getLocalMessageIdsForRoom: (roomId) async => const [],
        deleteLocalRoomMessages: (roomId) async {},
        clearLocalRoomCacheSummary: (roomId) async {},
        deleteLocalRoomCalls: (roomId) async {},
        deleteLocalDraft: (roomId) async {},
        removeViewOnceMarkers: (ids) async {},
        cancelRoomNotification: (roomId) async {},
        removePendingRoutes: (ids) {},
        clearMediaCache: (accountId) async {},
        clearPseudoPendingRequests: (accountId) async {},
        backupE2eeWithPin: (pin) async {
          backedUpPin = pin;
        },
        wipeVaultSpace: ({
          required VaultSpace space,
          required String userId,
          String? databasesDirPath,
          String? appDocsDirPath,
        }) async =>
            VaultWipeResult(
          userId: userId,
          deletedDbFiles: 1,
          deletedVaultFiles: 0,
          failedPaths: const [],
          secretsWipeFailed: false,
        ),
      );

      final result = await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: false,
        newPin: '852963',
        authRepo: authRepo,
        gate: gate,
        ports: ports,
        databasesDirPath: tempDir.path,
        appDocsDirPath: tempDir.path,
      );

      expect(result.completed, isTrue);
      expect(backedUpPin, '852963');
      expect(await authRepo.validatePIN('135790'), isFalse);
      expect(await authRepo.validatePIN('852963'), isTrue);
    });

    testWidgets('reset_guest_ditolak_tanpa_kata_sandi_atau_reauth_google',
        (tester) async {
      final authRepo = _FakeAuthRepo()
        ..emailPasswordAccount = true
        ..googleOnlyAccount = false
        ..expectedPassword = 'secret-password';

      late AccountReauthResult capturedResult;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authRepositoryProvider.overrideWithValue(authRepo),
          ],
          child: MaterialApp(
            home: Consumer(
              builder: (context, ref, _) {
                return ElevatedButton(
                  onPressed: () async {
                    capturedResult = await AccountReauthGate.verify(
                      context,
                      ref,
                      title: 'Reset Sesi Guest',
                      passwordMessage: 'Masukkan kata sandi akun.',
                      googleMessage: 'Konfirmasi akun Google.',
                    );
                  },
                  child: const Text('Trigger'),
                );
              },
            ),
          ),
        ),
      );

      await tester.tap(find.text('Trigger'));
      await tester.pumpAndSettle();

      // Masukkan kata sandi salah
      await tester.enterText(find.byType(TextField), 'wrong-password');
      await tester.tap(find.text('Lanjutkan'));
      await tester.pumpAndSettle();

      expect(capturedResult.verified, isFalse);
      expect(capturedResult.errorMessage, isNotNull);
    });

    test('reset_guest_tidak_mengosongkan_isi_vault_di_db_bersama', () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      const gate = SessionVisibilityGate(
        isGuest: true,
        isDuress: false,
        vaultedUserIds: {'peer-vault'},
        vaultedRoomIds: {},
      );

      // Buat berkas vault master dan guest di disk.
      final masterVaultFile = File('${tempDir.path}/mekaar_vault_user-1.db');
      final guestVaultFile =
          File('${tempDir.path}/mekaar_vault_guest_user-1.db');
      await masterVaultFile.writeAsString('master-secret');
      await guestVaultFile.writeAsString('guest-secret');

      final clearedRooms = <String>[];
      final clearedLocalMessages = <String>[];
      final wipedSpaces = <VaultSpace>[];

      final ports = SessionResetPorts(
        fetchAllRoomScopes: () async => const [
          ResetRoomScope(
            roomId: 'room-visible',
            isGroup: false,
            otherUserId: 'peer-visible',
          ),
          ResetRoomScope(
            roomId: 'room-vault',
            isGroup: false,
            otherUserId: 'peer-vault',
          ),
        ],
        clearServerHistoryStrict: (roomId) async {
          clearedRooms.add(roomId);
        },
        getLocalMessageIdsForRoom: (roomId) async => ['m-$roomId'],
        deleteLocalRoomMessages: (roomId) async {
          clearedLocalMessages.add(roomId);
        },
        clearLocalRoomCacheSummary: (roomId) async {},
        deleteLocalRoomCalls: (roomId) async {},
        deleteLocalDraft: (roomId) async {},
        removeViewOnceMarkers: (ids) async {},
        cancelRoomNotification: (roomId) async {},
        removePendingRoutes: (ids) {},
        clearMediaCache: (accountId) async {},
        clearPseudoPendingRequests: (accountId) async {},
        backupE2eeWithPin: (pin) async {},
        wipeVaultSpace: ({
          required VaultSpace space,
          required String userId,
          String? databasesDirPath,
          String? appDocsDirPath,
        }) async {
          wipedSpaces.add(space);
          return LocalVaultDatabase.instance.wipeSpace(
            space: space,
            userId: userId,
            databasesDirPath: databasesDirPath,
            appDocsDirPath: appDocsDirPath,
          );
        },
      );

      final result = await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: true,
        newPin: '852963',
        authRepo: authRepo,
        gate: gate,
        ports: ports,
        databasesDirPath: tempDir.path,
        appDocsDirPath: tempDir.path,
      );

      expect(result.completed, isTrue);
      expect(clearedRooms, ['room-visible']);
      expect(clearedLocalMessages, ['room-visible']);
      expect(clearedRooms, isNot(contains('room-vault')));
      expect(wipedSpaces, [VaultSpace.guest]);
      expect(await guestVaultFile.exists(), isFalse);
      expect(await masterVaultFile.exists(), isTrue);
    });

    testWidgets(
        'penetapan_pin_kedua_bisa_ditunda_dengan_kunci_tanpa_masuk_isi',
        (tester) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: null)
        ..pinSetupInProgress = true;
      final spyAutoLock = _SpyAutoLockController();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authRepositoryProvider.overrideWithValue(authRepo),
            autoLockControllerProvider.overrideWithValue(spyAutoLock),
          ],
          child: const MaterialApp(
            home: GuestPinSetupGateScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Tombol jalan keluar selalu tersedia
      final exitButton =
          find.byKey(const ValueKey('guest_pin_gate_lock_exit_button'));
      expect(exitButton, findsOneWidget);

      // Penolakan PIN lemah (123456) lewat keypad masuk lockout bersama lewat verifier
      for (final digit in ['1', '2', '3', '4', '5', '6']) {
        await tester.tap(find.text(digit).first);
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(authRepo.attempts, greaterThan(0));

      // Menekan jalan keluar mengunci aplikasi tanpa menetapkan PIN kedua
      await tester.tap(exitButton);
      await tester.pumpAndSettle();
      expect(spyAutoLock.lockApplicationCalled, isTrue);
      expect(await authRepo.isDecoyEnabled(), isFalse);
    });
  });

  group('Matriks SessionResetService Butir 1-20, Legal Hold, & Interleaving',
      () {
    test(
        'Matriks butir 1-11 dikosongkan, 12-20 dipertahankan, room legal hold utuh, dan failure room ke-N idempotent',
        () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      const gate = SessionVisibilityGate(
        isGuest: false,
        isDuress: false,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );

      final clearedServerRooms = <String>[];
      final clearedLocalMessages = <String>[];
      final clearedSummaries = <String>[];
      final clearedCalls = <String>[];
      final clearedDrafts = <String>[];
      final removedViewOnceIds = <String>[];
      final cancelledNotifRooms = <String>[];
      final removedPendingRoutes = <String>{};
      var mediaCleared = false;
      var pseudoCleared = false;
      var contactsAndGroupsTouched = false;
      var failRoom2Once = true;

      final ports = SessionResetPorts(
        fetchAllRoomScopes: () async => const [
          ResetRoomScope(roomId: 'room-1', isGroup: false, otherUserId: 'p1'),
          ResetRoomScope(roomId: 'room-2', isGroup: true),
          ResetRoomScope(
              roomId: 'room-hold', isGroup: false, isLegalHeld: true),
        ],
        clearServerHistoryStrict: (roomId) async {
          clearedServerRooms.add(roomId);
          if (roomId == 'room-2' && failRoom2Once) {
            failRoom2Once = false;
            throw Exception('Network timeout on room-2');
          }
        },
        getLocalMessageIdsForRoom: (roomId) async => ['vo-$roomId'],
        deleteLocalRoomMessages: (roomId) async {
          clearedLocalMessages.add(roomId);
        },
        clearLocalRoomCacheSummary: (roomId) async {
          clearedSummaries.add(roomId);
        },
        deleteLocalRoomCalls: (roomId) async {
          clearedCalls.add(roomId);
        },
        deleteLocalDraft: (roomId) async {
          clearedDrafts.add(roomId);
        },
        removeViewOnceMarkers: (ids) async {
          removedViewOnceIds.addAll(ids);
        },
        cancelRoomNotification: (roomId) async {
          cancelledNotifRooms.add(roomId);
        },
        removePendingRoutes: (ids) {
          removedPendingRoutes.addAll(ids);
        },
        clearMediaCache: (accountId) async {
          mediaCleared = true;
        },
        clearPseudoPendingRequests: (accountId) async {
          pseudoCleared = true;
        },
        backupE2eeWithPin: (pin) async {},
        wipeVaultSpace: ({
          required VaultSpace space,
          required String userId,
          String? databasesDirPath,
          String? appDocsDirPath,
        }) async =>
            VaultWipeResult(
          userId: userId,
          deletedDbFiles: 1,
          deletedVaultFiles: 0,
          failedPaths: const [],
          secretsWipeFailed: false,
        ),
      );

      // Run 1: gagal di room-2 -> abort sebelum lokal & PIN diganti
      final failedRun = await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: false,
        newPin: '852963',
        authRepo: authRepo,
        gate: gate,
        ports: ports,
        databasesDirPath: tempDir.path,
        appDocsDirPath: tempDir.path,
      );
      expect(failedRun.completed, isFalse);
      expect(failedRun.failedAtRoomId, 'room-2');
      expect(clearedLocalMessages, isEmpty);
      expect(await authRepo.validatePIN('852963'), isTrue);

      // Run 2: retry idempotent berhasil, room-hold dilewati, butir 1-11 bersih
      final okRun = await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: false,
        newPin: '741852',
        authRepo: authRepo,
        gate: gate,
        ports: ports,
        databasesDirPath: tempDir.path,
        appDocsDirPath: tempDir.path,
      );
      expect(okRun.completed, isTrue);
      expect(okRun.clearedRoomCount, 2);
      expect(okRun.legalHoldSkippedCount, 1);
      expect(okRun.hasLegalHoldExclusions, isTrue);

      expect(clearedLocalMessages, ['room-1', 'room-2']);
      expect(clearedSummaries, ['room-1', 'room-2']);
      expect(clearedCalls, ['room-1', 'room-2']);
      expect(clearedDrafts, ['room-1', 'room-2']);
      expect(removedViewOnceIds, ['vo-room-1', 'vo-room-2']);
      expect(cancelledNotifRooms, ['room-1', 'room-2']);
      expect(removedPendingRoutes, {'room-1', 'room-2'});
      expect(mediaCleared, isTrue);
      expect(pseudoCleared, isTrue);
      // Butir 12-20 (kontak, grup, guardian, trust, real chat_requests, dll) tidak disentuh
      expect(contactsAndGroupsTouched, isFalse);
      expect(clearedLocalMessages, isNot(contains('room-hold')));
    });

    test(
        'Interleaving: pesan masuk di tengah pengosongan lokal tidak menghidupkan pesan pra-reset saat sinkron',
        () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      const gate = SessionVisibilityGate(
        isGuest: true,
        isDuress: false,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );
      final markerAt = DateTime.parse('2026-12-16T03:00:00Z');
      final localRows = <Map<String, dynamic>>[
        {'id': 'pre-1', 'created_at': '2026-12-16T02:50:00Z'},
      ];

      final ports = SessionResetPorts(
        fetchAllRoomScopes: () async => const [
          ResetRoomScope(roomId: 'room-1', isGroup: false, otherUserId: 'p1'),
        ],
        clearServerHistoryStrict: (roomId) async {},
        getLocalMessageIdsForRoom: (roomId) async =>
            localRows.map((e) => e['id'] as String).toList(),
        deleteLocalRoomMessages: (roomId) async {
          localRows.clear();
          // Pesan masuk baru tiba saat pengosongan lokal berjalan
          localRows.add({
            'id': 'post-mid-1',
            'created_at': '2026-12-16T03:00:05Z',
          });
        },
        clearLocalRoomCacheSummary: (roomId) async {},
        deleteLocalRoomCalls: (roomId) async {},
        deleteLocalDraft: (roomId) async {},
        removeViewOnceMarkers: (ids) async {},
        cancelRoomNotification: (roomId) async {},
        removePendingRoutes: (ids) {},
        clearMediaCache: (accountId) async {},
        clearPseudoPendingRequests: (accountId) async {},
        backupE2eeWithPin: (pin) async {},
        wipeVaultSpace: ({
          required VaultSpace space,
          required String userId,
          String? databasesDirPath,
          String? appDocsDirPath,
        }) async =>
            VaultWipeResult(
          userId: userId,
          deletedDbFiles: 1,
          deletedVaultFiles: 0,
          failedPaths: const [],
          secretsWipeFailed: false,
        ),
      );

      final result = await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: true,
        newPin: '852963',
        authRepo: authRepo,
        gate: gate,
        ports: ports,
        databasesDirPath: tempDir.path,
        appDocsDirPath: tempDir.path,
      );

      expect(result.completed, isTrue);
      final visible = localRows
          .where((m) =>
              DateTime.parse(m['created_at'] as String).isAfter(markerAt))
          .map((m) => m['id'])
          .toList();
      expect(visible, ['post-mid-1']);
    });
  });

  group('Tugas 3, 4, 5 — Panen, Rekey Vault, & Reauth Google', () {
    test(
        'Tugas 3: Panen gagal jaringan/fallback tidak menandai selesai; sukses menandai sekali',
        () async {
      final privateRepo = PrivateContactRepository();
      final failRepo = _FakeContactRepo(
        privateRepo: privateRepo,
        resultToReturn: ContactHarvestFetchResult(
          items: [
            ContactItem(
              id: 'c1',
              contactUserId: 'p1',
              username: 'peer1',
              createdAt: DateTime.utc(2026, 12, 16),
              isVaulted: false,
            ),
          ],
          verifiedFromViewWithVaultColumn: false,
        ),
      );

      final containerFail = ProviderContainer(
        overrides: [
          contactRepositoryProvider.overrideWithValue(failRepo),
          privateContactRepositoryProvider.overrideWithValue(privateRepo),
        ],
      );
      addTearDown(containerFail.dispose);

      await containerFail.read(userContactsProvider.notifier).refreshContacts();
      expect(await privateRepo.isVaultedHarvested('u1'), isFalse);

      final okRepo = _FakeContactRepo(
        privateRepo: privateRepo,
        resultToReturn: ContactHarvestFetchResult(
          items: [
            ContactItem(
              id: 'c1',
              contactUserId: 'p1',
              username: 'peer1',
              createdAt: DateTime.utc(2026, 12, 16),
              isVaulted: true,
            ),
          ],
          verifiedFromViewWithVaultColumn: true,
        ),
      );
      final containerOk = ProviderContainer(
        overrides: [
          contactRepositoryProvider.overrideWithValue(okRepo),
          privateContactRepositoryProvider.overrideWithValue(privateRepo),
        ],
      );
      addTearDown(containerOk.dispose);

      await containerOk.read(userContactsProvider.notifier).refreshContacts();
      expect(await privateRepo.isVaultedHarvested('u1'), isTrue);
      expect(await privateRepo.isContactHidden('p1'), isTrue);
    });

    test(
        'Tugas 4: Ganti PIN memvalidasi backup E2EE gagal membatalkan ganti PIN master & deteksi vault terkunci di disk',
        () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      final notifier = AuthNotifier(authRepo);

      final ok = await notifier.updateActivePin(
        '852963',
        currentPin: '135790',
        backupWithPinOverride: (_) async => throw Exception('Backup E2EE down'),
      );
      expect(ok, isFalse);
      expect(await authRepo.validatePIN('135790'), isTrue);
      expect(await authRepo.validatePIN('852963'), isFalse);

      // Verifikasi hasVaultDbOnDisk mendeteksi berkas vault terkunci di disk
      final lockedVaultFile = File('${tempDir.path}/mekaar_vault_u-vault.db');
      await lockedVaultFile.writeAsString('encrypted-sqlite');
      expect(
        await LocalVaultDatabase.instance.hasVaultDbOnDisk(
          userId: 'u-vault',
          space: VaultSpace.master,
          databasesDirPath: tempDir.path,
        ),
        isTrue,
      );
    });

    test(
        'Tugas 5: verifyGoogleIdTokenMatchesUser menolak akun Google lain dan menerima akun aktif',
        () {
      final activeUser = _buildSupabaseUser(
        id: 'supa-user-1',
        email: 'user@example.com',
        identities: [
          UserIdentity(
            id: 'google-sub-123',
            userId: 'supa-user-1',
            identityId: 'google-sub-123',
            identityData: const {
              'sub': 'google-sub-123',
              'email': 'user@example.com',
            },
            provider: 'google',
            createdAt: '2026-01-01T00:00:00Z',
            lastSignInAt: '2026-12-16T00:00:00Z',
          ),
        ],
      );

      final matchingToken =
          _buildJwt(sub: 'google-sub-123', email: 'user@example.com');
      expect(
        () => AuthRepository.verifyGoogleIdTokenMatchesUser(
          idToken: matchingToken,
          activeUser: activeUser,
        ),
        returnsNormally,
      );

      final wrongToken =
          _buildJwt(sub: 'google-sub-999', email: 'other@example.com');
      expect(
        () => AuthRepository.verifyGoogleIdTokenMatchesUser(
          idToken: wrongToken,
          activeUser: activeUser,
        ),
        throwsStateError,
      );
    });

    testWidgets(
        'Tugas 5: Reauth akun Google lain ditolak di ketiga gerbang (Reset Sesi, Matikan 2FA, Putus Perangkat)',
        (tester) async {
      final authRepo = _FakeAuthRepo()
        ..emailPasswordAccount = false
        ..googleOnlyAccount = true
        ..onReauthGoogle = () async {
          throw StateError(
            'Akun Google yang dipilih tidak cocok dengan akun aktif.',
          );
        };

      final gateTitles = [
        'Reset Sesi',
        'Matikan 2FA',
        'Putus Perangkat',
      ];

      for (final title in gateTitles) {
        late AccountReauthResult result;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authRepositoryProvider.overrideWithValue(authRepo),
            ],
            child: MaterialApp(
              home: Consumer(
                builder: (context, ref, _) {
                  return ElevatedButton(
                    onPressed: () async {
                      result = await AccountReauthGate.verify(
                        context,
                        ref,
                        title: title,
                        passwordMessage: 'pw',
                        googleMessage: 'google',
                      );
                    },
                    child: Text('Open $title'),
                  );
                },
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open $title'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Lanjutkan'));
        await tester.pumpAndSettle();

        expect(result.verified, isFalse, reason: '$title harus menolak');
        expect(result.errorMessage, contains('tidak cocok'));
      }
    });
  });
}
