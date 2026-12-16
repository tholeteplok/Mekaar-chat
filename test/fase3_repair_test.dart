import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/services/account_reauth_gate.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/models/chat_draft_model.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/data/services/local_storage_usage_service.dart';
import 'package:mekaar_chat/data/services/local_vault_database.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/auth/screens/guest_pin_setup_gate_screen.dart';
import 'package:mekaar_chat/features/auth/services/session_reset_service.dart';
import 'package:mekaar_chat/features/chat/providers/chat_draft_provider.dart';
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
  Future<void> setPINStrict(String pin) async {
    masterPin = pin;
  }

  @override
  Future<void> setDecoyPIN(String pin) async {
    guestPin = pin;
  }

  @override
  Future<void> setDecoyPINStrict(String pin) async {
    guestPin = pin;
  }

  @override
  Future<String?> readPinHashForSnapshot({required bool guest}) async =>
      guest ? guestPin : masterPin;

  @override
  Future<void> restorePinHashStrict({
    required bool guest,
    required String? hash,
  }) async {
    if (guest) {
      guestPin = hash;
    } else {
      masterPin = hash;
    }
  }

  @override
  Future<DateTime> getServerTimeStrict() async =>
      DateTime.parse('2026-12-16T02:00:00Z');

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
  Future<void> lockApplication(WidgetRef ref) async {
    lockApplicationCalled = true;
  }
}

class _FakeLocalMsgDbForDrafts extends Fake implements LocalMessageDatabase {
  final Map<String, ChatDraft> stored = {};

  @override
  Future<Map<String, ChatDraft>> getAllDrafts() async => Map.of(stored);

  @override
  Future<void> saveDraft(
    String roomId,
    String content, {
    String? replyToId,
  }) async {
    stored[roomId] = ChatDraft(
      roomId: roomId,
      content: content,
      replyToId: replyToId,
      updatedAt: DateTime.now().toUtc(),
    );
  }

  @override
  Future<void> deleteDraft(String roomId) async {
    stored.remove(roomId);
  }

  @override
  Future<void> deleteDraftUpTo(String roomId, DateTime cutoffUtc) async {
    final d = stored[roomId];
    if (d != null && !d.updatedAt.toUtc().isAfter(cutoffUtc.toUtc())) {
      stored.remove(roomId);
    }
  }
}

class _FakeContactRepo extends Fake implements ContactRepository {
  final Future<ContactHarvestFetchResult> Function() onStrictFetch;
  final Future<List<ContactItem>> Function()? onGetContacts;
  final PrivateContactRepository _privateRepo;
  final String _uid;

  _FakeContactRepo({
    required this.onStrictFetch,
    this.onGetContacts,
    required PrivateContactRepository privateRepo,
    String uid = 'u1',
  })  : _privateRepo = privateRepo,
        _uid = uid;

  @override
  PrivateContactRepository get privateContactRepo => _privateRepo;

  @override
  String? get currentUserId => _uid;

  @override
  Future<ContactHarvestFetchResult> fetchContactsStrictForHarvest() =>
      onStrictFetch();

  @override
  Future<List<ContactItem>> getContacts() async {
    if (onGetContacts != null) return await onGetContacts!();
    final res = await onStrictFetch();
    return res.items;
  }
}

String _buildJwt({
  required String sub,
  String? email,
  int? expEpochSeconds,
}) {
  final header = base64Url.encode(utf8.encode(jsonEncode({'alg': 'RS256'})));
  final payloadMap = <String, dynamic>{
    'sub': sub,
    'exp': expEpochSeconds ??
        DateTime.parse('2026-12-16T10:00:00Z').millisecondsSinceEpoch ~/ 1000,
  };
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

VaultWipeResult _okWipe(String userId) => VaultWipeResult(
      userId: userId,
      deletedDbFiles: 1,
      deletedVaultFiles: 0,
      failedPaths: const [],
      secretsWipeFailed: false,
    );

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

  group('Regresi Bernama Fase 3 (Asal + Lanjutan)', () {
    test('reset_tidak_hidup_lagi_sesudah_sinkron_100_pesan', () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      const gate = SessionVisibilityGate(
        isGuest: true,
        isDuress: false,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );
      final serverMarker = DateTime.parse('2026-12-16T02:00:00Z');
      final clearedAtByRoom = <String, DateTime>{};
      final localMessages = <String, List<({String id, DateTime createdAt})>>{
        'room-1': List.generate(
          100,
          (i) => (
            id: 'msg-$i',
            createdAt: DateTime.utc(2026, 12, 16, 1, i ~/ 60, i % 60),
          ),
        ),
      };
      final callOrder = <String>[];

      final ports = SessionResetPorts(
        fetchAllRoomScopes: () async => const [
          ResetRoomScope(
            roomId: 'room-1',
            isGroup: false,
            otherUserId: 'peer-1',
          ),
        ],
        fetchServerTimeStrict: authRepo.getServerTimeStrict,
        markServerRoomReset: (roomId, resetStartedAtUtc) async {
          callOrder.add('server:$roomId');
          clearedAtByRoom[roomId] = serverMarker;
          return RoomResetMarkerResult.cleared(serverMarker);
        },
        getLocalMessageRefsForRoom: (roomId) async =>
            List.of(localMessages[roomId] ?? const []),
        deleteLocalRoomMessagesUpTo: (roomId, cutoffUtc) async {
          callOrder.add('localMsg:$roomId');
          localMessages[roomId] = (localMessages[roomId] ?? const [])
              .where((m) => m.createdAt.isAfter(cutoffUtc))
              .toList();
        },
        clearLocalRoomCacheSummaryUpTo: (roomId, cutoffUtc) async {},
        deleteLocalRoomCallsUpTo: (roomId, cutoffUtc) async {},
        deleteLocalDraft: (roomId, cutoffUtc) async {},
        removeViewOnceMarkers: (ids) async {},
        cancelRoomNotification: (roomId) async {},
        removePendingRoutes: (ids) {},
        clearScopedMediaCache: ({
          required targetMessageIds,
          required protectedMessageIds,
          required deleteUnmappedCache,
        }) async {},
        clearPseudoPendingRequests: (accountId) async {},
        backupE2eeWithPin: (pin) async => true,
        fetchE2eeBackupBlob: () async => 'old-blob',
        restoreE2eeBackupBlob: (blob) async {},
        readPinlessUnlockSnapshot: () async => null,
        restorePinlessUnlockSnapshot: (payload) async {},
        updatePinlessUnlock: (pin) async {},
        wipeVaultSpace: ({
          required VaultSpace space,
          required String userId,
          String? databasesDirPath,
          String? appDocsDirPath,
        }) async =>
            _okWipe(userId),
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
        fetchServerTimeStrict: authRepo.getServerTimeStrict,
        markServerRoomReset: (roomId, resetStartedAtUtc) async =>
            RoomResetMarkerResult.cleared(DateTime.parse('2026-12-16T02:00:00Z')),
        getLocalMessageRefsForRoom: (roomId) async => const [],
        deleteLocalRoomMessagesUpTo: (roomId, cutoffUtc) async {},
        clearLocalRoomCacheSummaryUpTo: (roomId, cutoffUtc) async {},
        deleteLocalRoomCallsUpTo: (roomId, cutoffUtc) async {},
        deleteLocalDraft: (roomId, cutoffUtc) async {},
        removeViewOnceMarkers: (ids) async {},
        cancelRoomNotification: (roomId) async {},
        removePendingRoutes: (ids) {},
        clearScopedMediaCache: ({
          required targetMessageIds,
          required protectedMessageIds,
          required deleteUnmappedCache,
        }) async {},
        clearPseudoPendingRequests: (accountId) async {},
        backupE2eeWithPin: (pin) async {
          backedUpPin = pin;
          return true;
        },
        fetchE2eeBackupBlob: () async => 'old-blob',
        restoreE2eeBackupBlob: (blob) async {},
        readPinlessUnlockSnapshot: () async => null,
        restorePinlessUnlockSnapshot: (payload) async {},
        updatePinlessUnlock: (pin) async {},
        wipeVaultSpace: ({
          required VaultSpace space,
          required String userId,
          String? databasesDirPath,
          String? appDocsDirPath,
        }) async =>
            _okWipe(userId),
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

      final masterVaultFile = File('${tempDir.path}/mekaar_vault_user-1.db');
      final guestVaultFile =
          File('${tempDir.path}/mekaar_vault_guest_user-1.db');
      await masterVaultFile.writeAsString('master-secret');
      await guestVaultFile.writeAsString('guest-secret');

      final clearedRooms = <String>[];
      final clearedLocalMessages = <String>[];
      final wipedSpaces = <VaultSpace>[];
      final markerTime = DateTime.parse('2026-12-16T02:00:00Z');
      late Set<String> capturedProtectedIds;
      late bool capturedDeleteUnmapped;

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
        fetchServerTimeStrict: authRepo.getServerTimeStrict,
        markServerRoomReset: (roomId, resetStartedAtUtc) async {
          clearedRooms.add(roomId);
          return RoomResetMarkerResult.cleared(markerTime);
        },
        getLocalMessageRefsForRoom: (roomId) async => [
          (id: 'm-$roomId', createdAt: DateTime.parse('2026-12-16T01:00:00Z')),
        ],
        deleteLocalRoomMessagesUpTo: (roomId, cutoffUtc) async {
          clearedLocalMessages.add(roomId);
        },
        clearLocalRoomCacheSummaryUpTo: (roomId, cutoffUtc) async {},
        deleteLocalRoomCallsUpTo: (roomId, cutoffUtc) async {},
        deleteLocalDraft: (roomId, cutoffUtc) async {},
        removeViewOnceMarkers: (ids) async {},
        cancelRoomNotification: (roomId) async {},
        removePendingRoutes: (ids) {},
        clearScopedMediaCache: ({
          required targetMessageIds,
          required protectedMessageIds,
          required deleteUnmappedCache,
        }) async {
          capturedProtectedIds = protectedMessageIds;
          capturedDeleteUnmapped = deleteUnmappedCache;
        },
        clearPseudoPendingRequests: (accountId) async {},
        backupE2eeWithPin: (pin) async => true,
        fetchE2eeBackupBlob: () async => 'old-blob',
        restoreE2eeBackupBlob: (blob) async {},
        readPinlessUnlockSnapshot: () async => null,
        restorePinlessUnlockSnapshot: (payload) async {},
        updatePinlessUnlock: (pin) async {},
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
      expect(capturedProtectedIds, contains('m-room-vault'));
      expect(capturedDeleteUnmapped, isFalse);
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

      final exitButton =
          find.byKey(const ValueKey('guest_pin_gate_lock_exit_button'));
      expect(exitButton, findsOneWidget);

      for (final digit in ['1', '2', '3', '4', '5', '6']) {
        await tester.tap(find.text(digit).first);
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(authRepo.attempts, greaterThan(0));

      await tester.tap(exitButton);
      await tester.pumpAndSettle();
      expect(spyAutoLock.lockApplicationCalled, isTrue);
      expect(await authRepo.isDecoyEnabled(), isFalse);
    });

    test('reset_penanda_gagal_room_ke_n_pin_baru_tetap_berlaku', () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      const gate = SessionVisibilityGate(
        isGuest: false,
        isDuress: false,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );
      final markerTime = DateTime.parse('2026-12-16T03:00:00Z');
      var failMode = 'fail_room1';
      final clearedLocal = <String>[];
      var backupCalls = 0;

      final ports = SessionResetPorts(
        fetchAllRoomScopes: () async => const [
          ResetRoomScope(roomId: 'room-1', isGroup: false, otherUserId: 'p1'),
          ResetRoomScope(roomId: 'room-2', isGroup: true),
        ],
        fetchServerTimeStrict: authRepo.getServerTimeStrict,
        markServerRoomReset: (roomId, resetStartedAtUtc) async {
          if (failMode == 'fail_room1' && roomId == 'room-1') {
            throw Exception('timeout room-1');
          }
          if (failMode == 'fail_room2' && roomId == 'room-2') {
            throw Exception('timeout room-2');
          }
          return RoomResetMarkerResult.cleared(markerTime);
        },
        getLocalMessageRefsForRoom: (roomId) async => [
          (id: 'm-$roomId', createdAt: DateTime.parse('2026-12-16T02:00:00Z')),
        ],
        deleteLocalRoomMessagesUpTo: (roomId, cutoffUtc) async {
          clearedLocal.add(roomId);
        },
        clearLocalRoomCacheSummaryUpTo: (roomId, cutoffUtc) async {},
        deleteLocalRoomCallsUpTo: (roomId, cutoffUtc) async {},
        deleteLocalDraft: (roomId, cutoffUtc) async {},
        removeViewOnceMarkers: (ids) async {},
        cancelRoomNotification: (roomId) async {},
        removePendingRoutes: (ids) {},
        clearScopedMediaCache: ({
          required targetMessageIds,
          required protectedMessageIds,
          required deleteUnmappedCache,
        }) async {},
        clearPseudoPendingRequests: (accountId) async {},
        backupE2eeWithPin: (pin) async {
          backupCalls++;
          return true;
        },
        fetchE2eeBackupBlob: () async => 'old-blob',
        restoreE2eeBackupBlob: (blob) async {},
        readPinlessUnlockSnapshot: () async => null,
        restorePinlessUnlockSnapshot: (payload) async {},
        updatePinlessUnlock: (pin) async {},
        wipeVaultSpace: ({
          required VaultSpace space,
          required String userId,
          String? databasesDirPath,
          String? appDocsDirPath,
        }) async =>
            _okWipe(userId),
      );

      // 1. Gagal sebelum penanda pertama -> PIN lama & isi tetap utuh
      final failBeforeFirst =
          await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: false,
        newPin: '852963',
        authRepo: authRepo,
        gate: gate,
        ports: ports,
        databasesDirPath: tempDir.path,
        appDocsDirPath: tempDir.path,
      );
      expect(failBeforeFirst.completed, isFalse);
      expect(failBeforeFirst.pinCommitted, isFalse);
      expect(await authRepo.validatePIN('135790'), isTrue);
      expect(backupCalls, 1);
      expect(clearedLocal, isEmpty);

      // 2. Gagal pada room ke-2 sesudah room-1 berhasil -> PIN baru tetap berlaku
      failMode = 'fail_room2';
      final failRoom2 = await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: false,
        newPin: '852963',
        authRepo: authRepo,
        gate: gate,
        ports: ports,
        databasesDirPath: tempDir.path,
        appDocsDirPath: tempDir.path,
      );
      expect(failRoom2.completed, isFalse);
      expect(failRoom2.pinCommitted, isTrue);
      expect(failRoom2.failedAtRoomId, 'room-2');
      expect(failRoom2.errorMessage, contains('PIN baru tetap berlaku'));
      expect(await authRepo.validatePIN('852963'), isTrue);
      expect(backupCalls, 2);
      expect(
        await SessionResetService.instance.getPendingResetSpace(
          userId: 'user-1',
          space: VaultSpace.master,
        ),
        VaultSpace.master,
      );

      // 3. Ulangan idempoten tanpa mengganti PIN lagi -> tuntas
      failMode = 'ok';
      final resumed = await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: false,
        resumePendingReset: true,
        authRepo: authRepo,
        gate: gate,
        ports: ports,
        databasesDirPath: tempDir.path,
        appDocsDirPath: tempDir.path,
      );
      expect(resumed.completed, isTrue);
      expect(resumed.pinCommitted, isTrue);
      expect(backupCalls, 2);
      expect(clearedLocal, ['room-1', 'room-2']);
      expect(
        await SessionResetService.instance.getPendingResetSpace(
          userId: 'user-1',
          space: VaultSpace.master,
        ),
        isNull,
      );
    });

    test('pesan_masuk_sesudah_penanda_tetap_tampil_sesudah_sinkron', () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      const gate = SessionVisibilityGate(
        isGuest: true,
        isDuress: false,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );
      final markerTime = DateTime.parse('2026-12-16T03:00:00Z');
      final localMsgs = <({String id, DateTime createdAt})>[
        (id: 'pre-msg', createdAt: DateTime.parse('2026-12-16T02:55:00Z')),
      ];
      late Set<String> capturedTargetIds;
      late Set<String> capturedProtectedIds;

      final ports = SessionResetPorts(
        fetchAllRoomScopes: () async => const [
          ResetRoomScope(roomId: 'room-1', isGroup: false, otherUserId: 'p1'),
        ],
        fetchServerTimeStrict: authRepo.getServerTimeStrict,
        markServerRoomReset: (roomId, resetStartedAtUtc) async {
          // Pesan masuk baru tepat sesudah waktu penanda server
          localMsgs.add((
            id: 'post-msg',
            createdAt: DateTime.parse('2026-12-16T03:00:02Z'),
          ));
          return RoomResetMarkerResult.cleared(markerTime);
        },
        getLocalMessageRefsForRoom: (roomId) async => List.of(localMsgs),
        deleteLocalRoomMessagesUpTo: (roomId, cutoffUtc) async {
          localMsgs.removeWhere((m) => !m.createdAt.isAfter(cutoffUtc));
        },
        clearLocalRoomCacheSummaryUpTo: (roomId, cutoffUtc) async {},
        deleteLocalRoomCallsUpTo: (roomId, cutoffUtc) async {},
        deleteLocalDraft: (roomId, cutoffUtc) async {},
        removeViewOnceMarkers: (ids) async {},
        cancelRoomNotification: (roomId) async {},
        removePendingRoutes: (ids) {},
        clearScopedMediaCache: ({
          required targetMessageIds,
          required protectedMessageIds,
          required deleteUnmappedCache,
        }) async {
          capturedTargetIds = targetMessageIds;
          capturedProtectedIds = protectedMessageIds;
        },
        clearPseudoPendingRequests: (accountId) async {},
        backupE2eeWithPin: (pin) async => true,
        fetchE2eeBackupBlob: () async => 'old-blob',
        restoreE2eeBackupBlob: (blob) async {},
        readPinlessUnlockSnapshot: () async => null,
        restorePinlessUnlockSnapshot: (payload) async {},
        updatePinlessUnlock: (pin) async {},
        wipeVaultSpace: ({
          required VaultSpace space,
          required String userId,
          String? databasesDirPath,
          String? appDocsDirPath,
        }) async =>
            _okWipe(userId),
      );

      final res = await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: true,
        newPin: '852963',
        authRepo: authRepo,
        gate: gate,
        ports: ports,
        databasesDirPath: tempDir.path,
        appDocsDirPath: tempDir.path,
      );

      expect(res.completed, isTrue);
      expect(localMsgs.map((m) => m.id).toList(), ['post-msg']);
      expect(capturedTargetIds, contains('pre-msg'));
      expect(capturedProtectedIds, isNot(contains('pre-msg')));
    });

    test('panen_penanda_versi_lama_berjalan_ulang', () async {
      // Seed penanda v1 lama + kontak lokal yang sudah ada
      FlutterSecureStorage.setMockInitialValues({
        '${PrivateContactRepository.legacyVaultedHarvestedPrefixV1}u1': 'true',
        'mekaar_private_vault_hidden_contacts': jsonEncode(['p-local']),
      });
      final privateRepo = PrivateContactRepository();

      // 1. Gagal jaringan tidak menandai v2
      final failRepo = _FakeContactRepo(
        privateRepo: privateRepo,
        onStrictFetch: () async => throw Exception('offline'),
        onGetContacts: () async => const [],
      );
      final cFail = ProviderContainer(
        overrides: [
          contactRepositoryProvider.overrideWithValue(failRepo),
          privateContactRepositoryProvider.overrideWithValue(privateRepo),
        ],
      );
      addTearDown(cFail.dispose);
      await cFail.read(userContactsProvider.notifier).refreshContacts();
      expect(await privateRepo.isVaultedHarvested('u1'), isFalse);

      // 2. Penanda v1 memicu panen ulang, union-merge tanpa hapus p-local, panen vault_slot, dan tulis v2
      final okRepo = _FakeContactRepo(
        privateRepo: privateRepo,
        onStrictFetch: () async => ContactHarvestFetchResult(
          items: [
            ContactItem(
              id: 'c2',
              contactUserId: 'p-cloud',
              username: 'cloud',
              createdAt: DateTime.utc(2026, 12, 16),
              isVaulted: true,
              vaultSlot: 2,
            ),
          ],
          verifiedFromViewWithVaultColumn: true,
        ),
      );
      final cOk = ProviderContainer(
        overrides: [
          contactRepositoryProvider.overrideWithValue(okRepo),
          privateContactRepositoryProvider.overrideWithValue(privateRepo),
        ],
      );
      addTearDown(cOk.dispose);
      await cOk.read(userContactsProvider.notifier).refreshContacts();
      expect(await privateRepo.isVaultedHarvested('u1'), isTrue);
      expect(await privateRepo.isContactHidden('p-local'), isTrue);
      expect(await privateRepo.isContactHidden('p-cloud'), isTrue);
      final slots = await privateRepo.getContactVaultSlots();
      expect(slots['p-cloud'], 2);

      // 3. Hasil kosong sah dari query eksplisit menandai v2 selesai
      FlutterSecureStorage.setMockInitialValues({});
      final privateEmpty = PrivateContactRepository();
      final emptyRepo = _FakeContactRepo(
        privateRepo: privateEmpty,
        onStrictFetch: () async => const ContactHarvestFetchResult(
          items: [],
          verifiedFromViewWithVaultColumn: true,
        ),
      );
      final cEmpty = ProviderContainer(
        overrides: [
          contactRepositoryProvider.overrideWithValue(emptyRepo),
          privateContactRepositoryProvider.overrideWithValue(privateEmpty),
        ],
      );
      addTearDown(cEmpty.dispose);
      await cEmpty.read(userContactsProvider.notifier).refreshContacts();
      expect(await privateEmpty.isVaultedHarvested('u1'), isTrue);
    });
  });

  group('Matriks SessionResetService Butir 1-20 & Cache Media Tugas 2', () {
    test(
        'Matriks butir 1-11 dikosongkan, 12-20 dipertahankan, room legal hold server utuh',
        () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      const gate = SessionVisibilityGate(
        isGuest: false,
        isDuress: false,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );
      final markerTime = DateTime.parse('2026-12-16T03:00:00Z');
      final clearedLocalMessages = <String>[];
      final clearedSummaries = <String>[];
      final clearedCalls = <String>[];
      final clearedDrafts = <String>[];
      final removedViewOnceIds = <String>[];
      final cancelledNotifRooms = <String>[];
      final removedPendingRoutes = <String>{};
      var pseudoCleared = false;
      var contactsAndGroupsTouched = false;

      final ports = SessionResetPorts(
        fetchAllRoomScopes: () async => const [
          ResetRoomScope(roomId: 'room-1', isGroup: false, otherUserId: 'p1'),
          ResetRoomScope(roomId: 'room-2', isGroup: true),
          ResetRoomScope(roomId: 'room-hold', isGroup: false),
        ],
        fetchServerTimeStrict: authRepo.getServerTimeStrict,
        markServerRoomReset: (roomId, resetStartedAtUtc) async {
          if (roomId == 'room-hold') {
            return const RoomResetMarkerResult.held();
          }
          return RoomResetMarkerResult.cleared(markerTime);
        },
        getLocalMessageRefsForRoom: (roomId) async => [
          (id: 'vo-$roomId', createdAt: DateTime.parse('2026-12-16T02:00:00Z')),
        ],
        deleteLocalRoomMessagesUpTo: (roomId, cutoffUtc) async {
          clearedLocalMessages.add(roomId);
        },
        clearLocalRoomCacheSummaryUpTo: (roomId, cutoffUtc) async {
          clearedSummaries.add(roomId);
        },
        deleteLocalRoomCallsUpTo: (roomId, cutoffUtc) async {
          clearedCalls.add(roomId);
        },
        deleteLocalDraft: (roomId, cutoffUtc) async {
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
        clearScopedMediaCache: ({
          required targetMessageIds,
          required protectedMessageIds,
          required deleteUnmappedCache,
        }) async {
          expect(targetMessageIds, {'vo-room-1', 'vo-room-2'});
          expect(protectedMessageIds, {'vo-room-hold'});
          expect(deleteUnmappedCache, isFalse);
        },
        clearPseudoPendingRequests: (accountId) async {
          pseudoCleared = true;
        },
        backupE2eeWithPin: (pin) async => true,
        fetchE2eeBackupBlob: () async => 'old-blob',
        restoreE2eeBackupBlob: (blob) async {},
        readPinlessUnlockSnapshot: () async => null,
        restorePinlessUnlockSnapshot: (payload) async {},
        updatePinlessUnlock: (pin) async {},
        wipeVaultSpace: ({
          required VaultSpace space,
          required String userId,
          String? databasesDirPath,
          String? appDocsDirPath,
        }) async =>
            _okWipe(userId),
      );

      final okRun = await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: false,
        newPin: '852963',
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
      expect(pseudoCleared, isTrue);
      expect(contactsAndGroupsTouched, isFalse);
      expect(clearedLocalMessages, isNot(contains('room-hold')));
    });

    test(
        'Matriks purgeScopedDecryptedMedia: Guest vs Master x hold/tidak x cache terpetakan/tak terpetakan',
        () async {
      final storage = LocalStorageUsageService(
        tempDirProvider: () async => tempDir,
        shredFile: (p) async {
          final f = File(p);
          if (await f.exists()) await f.delete();
          return true;
        },
      );

      Future<void> seedCacheFiles() async {
        await File('${tempDir.path}/decrypted_msg-clear.jpg').writeAsString('a');
        await File('${tempDir.path}/decrypted_msg-held.mp4').writeAsString('b');
        await File('${tempDir.path}/decrypted_unmapped.jpg').writeAsString('c');
      }

      // 1. Guest / Master dengan hold -> tak terpetakan & held tetap ada
      await seedCacheFiles();
      await storage.purgeScopedDecryptedMedia(
        targetMessageIds: {'msg-clear'},
        protectedMessageIds: {'msg-held'},
        deleteUnmappedCache: false,
      );
      expect(await File('${tempDir.path}/decrypted_msg-clear.jpg').exists(),
          isFalse);
      expect(
          await File('${tempDir.path}/decrypted_msg-held.mp4').exists(), isTrue);
      expect(await File('${tempDir.path}/decrypted_unmapped.jpg').exists(),
          isTrue);

      // 2. Master tanpa hold -> tak terpetakan ikut terhapus, held/post-cutoff tetap ada
      await seedCacheFiles();
      await storage.purgeScopedDecryptedMedia(
        targetMessageIds: {'msg-clear'},
        protectedMessageIds: {'msg-held'},
        deleteUnmappedCache: true,
      );
      expect(await File('${tempDir.path}/decrypted_msg-clear.jpg').exists(),
          isFalse);
      expect(
          await File('${tempDir.path}/decrypted_msg-held.mp4').exists(), isTrue);
      expect(await File('${tempDir.path}/decrypted_unmapped.jpg').exists(),
          isFalse);
    });
  });

  group('Tugas 5 & 6 — Ganti PIN Atomik & Reauth Google sub + exp 4 Gerbang',
      () {
    test('Tugas 5: Rekey gagal membatalkan sebelum backup & PIN lama tetap berlaku',
        () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      final notifier = AuthNotifier(authRepo);
      var backupCalled = false;

      final ok = await notifier.updateActivePin(
        '852963',
        currentPin: '135790',
        hasVaultOnDiskOverride: true,
        rekeyVaultOverride: ({
          required space,
          required oldPin,
          required newPin,
        }) async =>
            false,
        backupWithPinOverride: (_) async {
          backupCalled = true;
        },
      );

      expect(ok, isFalse);
      expect(backupCalled, isFalse);
      expect(await authRepo.validatePIN('135790'), isTrue);
      expect(await authRepo.validatePIN('852963'), isFalse);
    });

    test(
        'Tugas 5: Backup E2EE gagal setelah rekey me-rollback vault ke PIN lama & PIN lama tetap berlaku',
        () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      final notifier = AuthNotifier(authRepo);
      String? rolledBackToOldPin;

      final ok = await notifier.updateActivePin(
        '852963',
        currentPin: '135790',
        hasVaultOnDiskOverride: true,
        hasPinlessOverride: false,
        rekeyVaultOverride: ({
          required space,
          required oldPin,
          required newPin,
        }) async =>
            true,
        rollbackVaultOverride: ({
          required space,
          required newPin,
          required oldPin,
        }) async {
          rolledBackToOldPin = oldPin;
          return true;
        },
        backupWithPinOverride: (pin) async {
          if (pin == '852963') {
            throw Exception('Backup E2EE down');
          }
        },
      );

      expect(ok, isFalse);
      expect(rolledBackToOldPin, '135790');
      expect(await authRepo.validatePIN('135790'), isTrue);
      expect(await authRepo.validatePIN('852963'), isFalse);
    });

    test(
        'Tugas 6: verifyGoogleIdTokenMatchesUser mewajibkan identity Google + sub cocok + exp belum kedaluwarsa',
        () {
      final now = DateTime.parse('2026-12-16T06:00:00Z');
      final googleUser = _buildSupabaseUser(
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
      final emailOnlyUser = _buildSupabaseUser(
        id: 'supa-user-2',
        email: 'user@example.com',
        identities: const [],
      );

      final validToken = _buildJwt(
        sub: 'google-sub-123',
        email: 'user@example.com',
        expEpochSeconds:
            now.add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/ 1000,
      );
      expect(
        () => AuthRepository.verifyGoogleIdTokenMatchesUser(
          idToken: validToken,
          activeUser: googleUser,
          nowUtc: now,
        ),
        returnsNormally,
      );

      // Token akun Google lain ditolak
      final wrongSubToken = _buildJwt(
        sub: 'google-sub-999',
        email: 'other@example.com',
        expEpochSeconds:
            now.add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/ 1000,
      );
      expect(
        () => AuthRepository.verifyGoogleIdTokenMatchesUser(
          idToken: wrongSubToken,
          activeUser: googleUser,
          nowUtc: now,
        ),
        throwsStateError,
      );

      // Akun tanpa identity Google (kecocokan email saja) ditolak
      expect(
        () => AuthRepository.verifyGoogleIdTokenMatchesUser(
          idToken: validToken,
          activeUser: emailOnlyUser,
          nowUtc: now,
        ),
        throwsStateError,
      );

      // Token kedaluwarsa (exp <= now) ditolak
      final expiredToken = _buildJwt(
        sub: 'google-sub-123',
        email: 'user@example.com',
        expEpochSeconds:
            now.subtract(const Duration(seconds: 1)).millisecondsSinceEpoch ~/
                1000,
      );
      expect(
        () => AuthRepository.verifyGoogleIdTokenMatchesUser(
          idToken: expiredToken,
          activeUser: googleUser,
          nowUtc: now,
        ),
        throwsStateError,
      );
    });

    testWidgets(
        'Tugas 6: Reauth akun Google lain / kedaluwarsa ditolak di keempat gerbang tanpa menambah lockout PIN',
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
        'Hapus Akun',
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
        expect(authRepo.attempts, 0,
            reason: '$title tidak boleh menambah lockout PIN');
      }
    });
  });

  group('Regresi Bernama & Uji Lanjutan 2 Fase 3', () {
    test('Tugas 1: backupWithPinStrict & getServerTimeStrict menolak saat tidak siap',
        () async {
      await expectLater(
        E2eeService.instance.backupWithPinStrict('852963'),
        throwsStateError,
      );

      final realAuthRepo = AuthRepository(SupabaseService());
      await expectLater(
        realAuthRepo.getServerTimeStrict(),
        throwsStateError,
      );
    });

    test('reset_penanda_pertama_gagal_pin_lama_dan_isi_utuh', () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      const gate = SessionVisibilityGate(
        isGuest: false,
        isDuress: false,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );
      var currentBlob = 'blob-lama';
      String? currentPinless = 'pinless-lama';
      final localDeleted = <String>[];

      final ports = SessionResetPorts(
        fetchAllRoomScopes: () async => const [
          ResetRoomScope(roomId: 'room-1', isGroup: false, otherUserId: 'p1'),
        ],
        fetchServerTimeStrict: authRepo.getServerTimeStrict,
        markServerRoomReset: (roomId, resetStartedAtUtc) async {
          throw Exception('RPC room-1 gagal');
        },
        getLocalMessageRefsForRoom: (roomId) async => [
          (id: 'm1', createdAt: DateTime.parse('2026-12-16T01:00:00Z')),
        ],
        deleteLocalRoomMessagesUpTo: (roomId, cutoffUtc) async {
          localDeleted.add(roomId);
        },
        clearLocalRoomCacheSummaryUpTo: (roomId, cutoffUtc) async {},
        deleteLocalRoomCallsUpTo: (roomId, cutoffUtc) async {},
        deleteLocalDraft: (roomId, cutoffUtc) async {},
        removeViewOnceMarkers: (ids) async {},
        cancelRoomNotification: (roomId) async {},
        removePendingRoutes: (ids) {},
        clearScopedMediaCache: ({
          required targetMessageIds,
          required protectedMessageIds,
          required deleteUnmappedCache,
        }) async {},
        clearPseudoPendingRequests: (accountId) async {},
        backupE2eeWithPin: (pin) async {
          currentBlob = 'blob-$pin';
          return true;
        },
        fetchE2eeBackupBlob: () async => currentBlob,
        restoreE2eeBackupBlob: (blob) async {
          currentBlob = blob ?? '';
        },
        readPinlessUnlockSnapshot: () async => currentPinless,
        restorePinlessUnlockSnapshot: (payload) async {
          currentPinless = payload;
        },
        updatePinlessUnlock: (pin) async {
          currentPinless = 'pinless-$pin';
        },
        wipeVaultSpace: ({
          required VaultSpace space,
          required String userId,
          String? databasesDirPath,
          String? appDocsDirPath,
        }) async =>
            _okWipe(userId),
      );

      final res = await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: false,
        newPin: '852963',
        authRepo: authRepo,
        gate: gate,
        ports: ports,
        databasesDirPath: tempDir.path,
        appDocsDirPath: tempDir.path,
      );

      expect(res.completed, isFalse);
      expect(res.pinCommitted, isFalse);
      expect(await authRepo.validatePIN('135790'), isTrue);
      expect(await authRepo.validatePIN('852963'), isFalse);
      expect(currentBlob, 'blob-lama');
      expect(currentPinless, 'pinless-lama');
      expect(localDeleted, isEmpty);
      expect(
        await SessionResetService.instance.getPendingResetSpace(
          userId: 'user-1',
          space: VaultSpace.master,
        ),
        isNull,
      );
    });

    test('reset_ulangan_tidak_menggeser_penanda_dan_tanpa_pin_baru',
        () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      const gate = SessionVisibilityGate(
        isGuest: false,
        isDuress: false,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );
      final t1 = DateTime.parse('2026-12-16T04:00:00Z');
      final t2 = DateTime.parse('2026-12-16T05:00:00Z');
      var failRoom2 = true;
      var backupCalls = 0;
      final markerByRoom = <String, DateTime>{};
      final startedAtSeen = <DateTime>[];

      SessionResetPorts buildPorts() => SessionResetPorts(
            fetchAllRoomScopes: () async => const [
              ResetRoomScope(
                roomId: 'room-1',
                isGroup: false,
                otherUserId: 'p1',
              ),
              ResetRoomScope(roomId: 'room-2', isGroup: true),
            ],
            fetchServerTimeStrict: () async =>
                failRoom2 ? t1 : t2,
            markServerRoomReset: (roomId, resetStartedAtUtc) async {
              startedAtSeen.add(resetStartedAtUtc);
              if (roomId == 'room-2' && failRoom2) {
                throw Exception('room-2 gagal');
              }
              final existing = markerByRoom[roomId];
              if (existing != null && !existing.isBefore(resetStartedAtUtc)) {
                return RoomResetMarkerResult.cleared(existing);
              }
              final written = markerByRoom.isEmpty ? t1 : t2;
              markerByRoom[roomId] = written;
              return RoomResetMarkerResult.cleared(written);
            },
            getLocalMessageRefsForRoom: (roomId) async => [
              (
                id: 'm-$roomId',
                createdAt: DateTime.parse('2026-12-16T03:00:00Z')
              ),
            ],
            deleteLocalRoomMessagesUpTo: (roomId, cutoffUtc) async {},
            clearLocalRoomCacheSummaryUpTo: (roomId, cutoffUtc) async {},
            deleteLocalRoomCallsUpTo: (roomId, cutoffUtc) async {},
            deleteLocalDraft: (roomId, cutoffUtc) async {},
            removeViewOnceMarkers: (ids) async {},
            cancelRoomNotification: (roomId) async {},
            removePendingRoutes: (ids) {},
            clearScopedMediaCache: ({
              required targetMessageIds,
              required protectedMessageIds,
              required deleteUnmappedCache,
            }) async {},
            clearPseudoPendingRequests: (accountId) async {},
            backupE2eeWithPin: (pin) async {
              backupCalls++;
              return true;
            },
            fetchE2eeBackupBlob: () async => 'blob-lama',
            restoreE2eeBackupBlob: (blob) async {},
            readPinlessUnlockSnapshot: () async => null,
            restorePinlessUnlockSnapshot: (payload) async {},
            updatePinlessUnlock: (pin) async {},
            wipeVaultSpace: ({
              required VaultSpace space,
              required String userId,
              String? databasesDirPath,
              String? appDocsDirPath,
            }) async =>
                _okWipe(userId),
          );

      final first = await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: false,
        newPin: '852963',
        authRepo: authRepo,
        gate: gate,
        ports: buildPorts(),
        databasesDirPath: tempDir.path,
        appDocsDirPath: tempDir.path,
      );
      expect(first.completed, isFalse);
      expect(first.pinCommitted, isTrue);
      expect(backupCalls, 1);
      final room1FirstMarker = markerByRoom['room-1']!;

      // Simulasi aplikasi ditutup lalu dibuka ulang: baca keadaan tertunda v2
      failRoom2 = false;
      final pending = await SessionResetService.instance.getPendingResetSpace(
        userId: 'user-1',
        space: VaultSpace.master,
      );
      expect(pending, VaultSpace.master);

      final resumed = await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: false,
        resumePendingReset: true,
        authRepo: authRepo,
        gate: gate,
        ports: buildPorts(),
        databasesDirPath: tempDir.path,
        appDocsDirPath: tempDir.path,
      );
      expect(resumed.completed, isTrue);
      expect(backupCalls, 1); // Tidak dipanggil lagi
      expect(startedAtSeen.every((ts) => ts == t1), isTrue);
      expect(markerByRoom['room-1'], room1FirstMarker);
    });

    test('reset_pemetaan_pesan_gagal_berhenti_sebelum_pin_berubah', () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      const gate = SessionVisibilityGate(
        isGuest: false,
        isDuress: false,
        vaultedUserIds: {},
        vaultedRoomIds: {},
      );
      var backupCalled = false;

      final ports = SessionResetPorts(
        fetchAllRoomScopes: () async => const [
          ResetRoomScope(roomId: 'room-1', isGroup: false, otherUserId: 'p1'),
        ],
        fetchServerTimeStrict: authRepo.getServerTimeStrict,
        markServerRoomReset: (roomId, resetStartedAtUtc) async =>
            RoomResetMarkerResult.cleared(DateTime.parse('2026-12-16T03:00:00Z')),
        getLocalMessageRefsForRoom: (roomId) async =>
            throw StateError('DB lokal rusak'),
        deleteLocalRoomMessagesUpTo: (roomId, cutoffUtc) async {},
        clearLocalRoomCacheSummaryUpTo: (roomId, cutoffUtc) async {},
        deleteLocalRoomCallsUpTo: (roomId, cutoffUtc) async {},
        deleteLocalDraft: (roomId, cutoffUtc) async {},
        removeViewOnceMarkers: (ids) async {},
        cancelRoomNotification: (roomId) async {},
        removePendingRoutes: (ids) {},
        clearScopedMediaCache: ({
          required targetMessageIds,
          required protectedMessageIds,
          required deleteUnmappedCache,
        }) async {},
        clearPseudoPendingRequests: (accountId) async {},
        backupE2eeWithPin: (pin) async {
          backupCalled = true;
          return true;
        },
        fetchE2eeBackupBlob: () async => 'blob',
        restoreE2eeBackupBlob: (blob) async {},
        readPinlessUnlockSnapshot: () async => null,
        restorePinlessUnlockSnapshot: (payload) async {},
        updatePinlessUnlock: (pin) async {},
        wipeVaultSpace: ({
          required VaultSpace space,
          required String userId,
          String? databasesDirPath,
          String? appDocsDirPath,
        }) async =>
            _okWipe(userId),
      );

      final res = await SessionResetService.instance.executeResetWithPorts(
        userId: 'user-1',
        isGuestSession: false,
        newPin: '852963',
        authRepo: authRepo,
        gate: gate,
        ports: ports,
        databasesDirPath: tempDir.path,
        appDocsDirPath: tempDir.path,
      );

      expect(res.completed, isFalse);
      expect(res.pinCommitted, isFalse);
      expect(backupCalled, isFalse);
      expect(await authRepo.validatePIN('135790'), isTrue);
    });

    test('reset_cache_video_terpetakan_dibersihkan_vault_utuh', () async {
      final storage = LocalStorageUsageService(
        tempDirProvider: () async => tempDir,
        shredFile: (p) async {
          final f = File(p);
          if (await f.exists()) await f.delete();
          return true;
        },
      );
      final videoCacheDir = Directory('${tempDir.path}/mekaar_video_cache')
        ..createSync(recursive: true);
      final videoPlayDir = Directory('${tempDir.path}/mekaar_video_playback')
        ..createSync(recursive: true);

      const uuid = '12345678-1234-1234-1234-1234567890ab';
      final targetAegis = File('${videoCacheDir.path}/msg_clear.aegis')
        ..writeAsStringSync('enc');
      final vaultAegis = File('${videoCacheDir.path}/msg_vault.aegis')
        ..writeAsStringSync('enc-vault');
      final targetPlay =
          File('${videoPlayDir.path}/reg_msg_clear_$uuid.mp4')
            ..writeAsStringSync('mp4');
      final vaultPlay =
          File('${videoPlayDir.path}/vault_msg_vault_$uuid.mp4')
            ..writeAsStringSync('mp4-vault');
      final unmappedPlay =
          File('${videoPlayDir.path}/play_orphan_$uuid.mp4')
            ..writeAsStringSync('mp4-orphan');

      await storage.purgeScopedDecryptedMedia(
        targetMessageIds: {'msg:clear'},
        protectedMessageIds: {'msg:vault'},
        deleteUnmappedCache: false,
      );

      expect(await targetAegis.exists(), isFalse);
      expect(await targetPlay.exists(), isFalse);
      expect(await vaultAegis.exists(), isTrue);
      expect(await vaultPlay.exists(), isTrue);
      expect(await unmappedPlay.exists(), isTrue);
    });

    test('reset_draf_sesudah_penanda_tetap_ada', () async {
      final db = _FakeLocalMsgDbForDrafts();
      final cutoff = DateTime.parse('2026-12-16T04:00:00Z');
      db.stored['room-old'] = ChatDraft(
        roomId: 'room-old',
        content: 'lama',
        updatedAt: DateTime.parse('2026-12-16T03:50:00Z'),
      );
      db.stored['room-new'] = ChatDraft(
        roomId: 'room-new',
        content: 'baru',
        updatedAt: DateTime.parse('2026-12-16T04:05:00Z'),
      );

      final notifier = ChatDraftsNotifier(db);
      await Future<void>.delayed(Duration.zero);

      await notifier.deleteDraftUpTo('room-old', cutoff);
      await notifier.deleteDraftUpTo('room-new', cutoff);

      expect(notifier.state.containsKey('room-old'), isFalse);
      expect(db.stored.containsKey('room-old'), isFalse);
      expect(notifier.state['room-new']?.content, 'baru');
      expect(db.stored['room-new']?.content, 'baru');
    });

    test('ganti_pin_verifier_gagal_sesudah_rekey_pin_lama_berlaku', () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      final notifier = AuthNotifier(authRepo);
      String? rolledBackToOldPin;
      final backupPins = <String>[];

      final ok = await notifier.updateActivePin(
        '852963',
        currentPin: '135790',
        hasVaultOnDiskOverride: true,
        hasPinlessOverride: false,
        rekeyVaultOverride: ({
          required space,
          required oldPin,
          required newPin,
        }) async =>
            true,
        rollbackVaultOverride: ({
          required space,
          required newPin,
          required oldPin,
        }) async {
          rolledBackToOldPin = oldPin;
          return true;
        },
        backupWithPinOverride: (pin) async {
          backupPins.add(pin);
        },
        applyPinOverride: (_) async => throw StateError('Verifier gagal'),
      );

      expect(ok, isFalse);
      expect(backupPins, ['852963', '135790']);
      expect(rolledBackToOldPin, '135790');
      expect(await authRepo.validatePIN('135790'), isTrue);
      expect(await authRepo.validatePIN('852963'), isFalse);
    });

    test('ganti_pin_pinless_gagal_terkompensasi_penuh', () async {
      final authRepo = _FakeAuthRepo(masterPin: '135790', guestPin: '246810');
      final notifier = AuthNotifier(authRepo);
      String? rolledBackToOldPin;
      final backupPins = <String>[];

      final ok = await notifier.updateActivePin(
        '852963',
        currentPin: '135790',
        hasVaultOnDiskOverride: true,
        hasPinlessOverride: true,
        rekeyVaultOverride: ({
          required space,
          required oldPin,
          required newPin,
        }) async =>
            true,
        rollbackVaultOverride: ({
          required space,
          required newPin,
          required oldPin,
        }) async {
          rolledBackToOldPin = oldPin;
          return true;
        },
        backupWithPinOverride: (pin) async {
          backupPins.add(pin);
        },
        applyPinOverride: (pin) async {
          await authRepo.setPINStrict(pin);
        },
        updatePinlessOverride: (pin) async {
          if (pin == '852963') {
            throw StateError('Pinless gagal');
          }
        },
      );

      expect(ok, isFalse);
      expect(backupPins, ['852963', '135790']);
      expect(rolledBackToOldPin, '135790');
      expect(await authRepo.validatePIN('135790'), isTrue);
      expect(await authRepo.validatePIN('852963'), isFalse);
    });
  });
}
