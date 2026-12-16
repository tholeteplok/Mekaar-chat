import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/group_sender_key_models.dart';
import 'package:mekaar_chat/data/models/user_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/services/aegis_memory_guard_service.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/local_vault_database.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/chat/providers/vault_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeLocalVaultDatabase extends Fake implements LocalVaultDatabase {
  int insertCount = 0;

  @override
  VaultSpace get activeSpace => VaultSpace.master;

  @override
  Future<void> insertItem(dynamic item) async {
    insertCount++;
  }
}

class _FakePostgrestFilterBuilder<T> extends Fake
    implements PostgrestFilterBuilder<T> {
  final Future<T> _future;

  _FakePostgrestFilterBuilder(this._future);

  @override
  PostgrestFilterBuilder<T> eq(String column, Object value) => this;

  @override
  Future<R> then<R>(
    FutureOr<R> Function(T value) onValue, {
    Function? onError,
  }) {
    return _future.then(onValue, onError: onError);
  }

  @override
  Future<T> catchError(
    Function onError, {
    bool Function(Object error)? test,
  }) {
    return _future.catchError(onError, test: test);
  }

  @override
  Future<T> whenComplete(FutureOr<void> Function() action) {
    return _future.whenComplete(action);
  }
}

class _FakeSupabaseQueryBuilder extends Fake implements SupabaseQueryBuilder {
  final List<Map<String, dynamic>> updates = [];

  @override
  PostgrestFilterBuilder<dynamic> update(Map<dynamic, dynamic> values) {
    updates.add(Map<String, dynamic>.from(values));
    return _FakePostgrestFilterBuilder<dynamic>(Future<dynamic>.value(null));
  }
}

class _FakeSupabaseClient extends Fake implements SupabaseClient {
  final _FakeSupabaseQueryBuilder profilesBuilder = _FakeSupabaseQueryBuilder();

  @override
  SupabaseQueryBuilder from(String table) {
    return profilesBuilder;
  }
}

class _FakeSupabaseService extends Fake implements SupabaseService {
  final _FakeSupabaseClient _client = _FakeSupabaseClient();

  @override
  final String? currentUserId;

  _FakeSupabaseService(this.currentUserId);

  @override
  SupabaseClient get client => _client;

  List<Map<String, dynamic>> get profileUpdates =>
      _client.profilesBuilder.updates;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Jalankan K-03 terlebih dahulu sebelum mock FlutterSecureStorage diaktifkan
  // agar channel platform asli dapat mensimulasikan kegagalan secure storage.
  group('Audit Kriptografi Gelombang 1 — Fail-Closed & Hardening', () {
    test(
      'K-03: kegagalan memuat salt / Argon2 tidak diam-diam turun ke kunci legacy',
      () async {
        const channel = MethodChannel(
          'plugins.it_nomads.com/flutter_secure_storage',
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
          throw PlatformException(
            code: 'KEYSTORE_UNAVAILABLE',
            message: 'Simulasi kegagalan keystore',
          );
        });

        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
        });

        await expectLater(
          () => DatabaseKeyService.instance.deriveVaultKeyForRekey(
            '123456',
            space: VaultSpace.master,
          ),
          throwsA(isA<PlatformException>()),
        );
      },
    );

    test(
      'K-02: saveMediaToVault gagal tertutup (fail-closed) tanpa menyalin plaintext saat slot kunci null',
      () async {
        await DatabaseKeyService.instance.lockVault();
        final tempDir = await Directory.systemTemp.createTemp('mekaar_k02_');
        final vaultDir = Directory('${tempDir.path}/vault');
        final sourceFile = File('${tempDir.path}/rahasia.txt');
        await sourceFile.writeAsString('dokumen rahasia K-02');

        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final fakeDb = _FakeLocalVaultDatabase();
        final repo = VaultRepository(fakeDb, vaultDir: vaultDir);

        await expectLater(
          () => repo.saveMediaToVault(
            sourceFile: sourceFile,
            originalMessageId: 'msg-k02',
          ),
          throwsStateError,
        );

        expect(fakeDb.insertCount, 0);
        expect(
          vaultDir.existsSync() ? vaultDir.listSync() : const <FileSystemEntity>[],
          isEmpty,
        );
      },
    );

    test(
      'K-04 Fase 1 (cacheProfile): melucuti pin_hash, duress_pin_hash, two_fa_secret, dan e2ee_key_backup dari SharedPreferences',
      () async {
        SharedPreferences.setMockInitialValues({});
        FlutterSecureStorage.setMockInitialValues({});
        const userId = '11111111-1111-4111-8111-111111111111';
        final fakeSupabase = _FakeSupabaseService(userId);
        final authRepo = AuthRepository(fakeSupabase);
        final now = DateTime.parse('2026-12-04T12:00:00Z');

        final profile = Profile(
          id: userId,
          username: 'uji_k04',
          email: 'uji@example.com',
          pinHash: 'salt123:argon2hashvalue',
          duressPinHash: 'salt456:duresshashvalue',
          twoFaSecret: 'TOTPSECRETKEY123',
          e2eeKeyBackup: '{"v":3,"ct":"rahasia_backup"}',
          createdAt: now,
          updatedAt: now,
        );

        await authRepo.cacheProfile(profile);

        final prefs = await SharedPreferences.getInstance();
        final rawCached = prefs.getString('cached_profile_$userId');
        expect(rawCached, isNotNull);

        final cachedMap = jsonDecode(rawCached!) as Map<String, dynamic>;
        expect(cachedMap['pin_hash'], isEmpty);
        expect(cachedMap.containsKey('duress_pin_hash'), isFalse);
        expect(cachedMap.containsKey('two_fa_secret'), isFalse);
        expect(cachedMap.containsKey('e2ee_key_backup'), isFalse);
        expect(prefs.getBool('has_pin_set_$userId'), isTrue);
      },
    );

    test(
      'K-04 (Argon2id lokal): setPIN & setDuressPIN menyimpan format Argon2id bersalt lokal dan terverifikasi lewat validatePIN/validateDuressPIN',
      () async {
        SharedPreferences.setMockInitialValues({});
        FlutterSecureStorage.setMockInitialValues({});
        const userId = '22222222-2222-4222-8222-222222222222';
        const pin = '258096';
        const duressPin = '690852';

        final fakeSupabase = _FakeSupabaseService(userId);
        final authRepo = AuthRepository(fakeSupabase);

        await authRepo.setPIN(pin);
        await authRepo.setDecoyPIN(duressPin);

        final storedPin =
            await const FlutterSecureStorage().read(key: 'pin_hash_$userId');
        expect(storedPin, isNotNull);
        expect(storedPin, contains(':'));
        expect(await authRepo.validatePIN(pin), isTrue);

        final storedGuest = await const FlutterSecureStorage()
            .read(key: 'decoy_pin_hash_$userId');
        expect(storedGuest, isNotNull);
        expect(storedGuest, contains(':'));
        expect(await authRepo.validateDecoyPIN(duressPin), isTrue);
      },
    );

    test(
      'K-05: mendeteksi dan menolak shared secret X25519 all-zero termasuk hasil ECDH titik small-order',
      () async {
        expect(
          E2eeService.isAllZeroSharedSecret(List<int>.filled(32, 0)),
          isTrue,
        );
        final nonZero = List<int>.filled(32, 0)..[31] = 1;
        expect(E2eeService.isAllZeroSharedSecret(nonZero), isFalse);

        final x25519 = X25519();
        final myKeyPair = await x25519.newKeyPair();
        final allZeroPeerPub = SimplePublicKey(
          List<int>.filled(32, 0),
          type: KeyPairType.x25519,
        );
        final shared = await x25519.sharedSecretKey(
          keyPair: myKeyPair,
          remotePublicKey: allZeroPeerPub,
        );
        final sharedBytes = await shared.extractBytes();
        expect(E2eeService.isAllZeroSharedSecret(sharedBytes), isTrue);
      },
    );

    test(
      'K-08: kegagalan MAC pada ciphertext bertanda-tangan Ed25519 valid tidak memajukan ratchet counter maupun menyimpan skipped key',
      () async {
        const groupId = 'grp_k08_test';
        const aliceId = 'alice_k08';
        final ed = Ed25519();
        final aliceIdentity = await ed.newKeyPairFromSeed(List<int>.filled(32, 7));
        final bobIdentity = await ed.newKeyPairFromSeed(List<int>.filled(32, 8));

        final aliceStore = InMemorySenderKeyStore();
        final bobStore = InMemorySenderKeyStore();
        final aliceE2ee = GroupE2eeService(
          store: aliceStore,
          initialIdentityKeyPair: aliceIdentity,
        );
        final bobE2ee = GroupE2eeService(
          store: bobStore,
          initialIdentityKeyPair: bobIdentity,
        );

        final record = await aliceE2ee.generateSenderKey(groupId, keyId: 1);
        final initialChain = List<int>.from(record.chainKey);
        await bobE2ee.registerSenderKeyState(
          groupId: groupId,
          senderId: aliceId,
          keyId: record.keyId,
          chainKey: initialChain,
          signingPublicKeyBytes: record.signingPublicKeyBytes,
          counter: record.counter,
        );

        // Pesan sah counter 0 dan counter 1
        final valid0 = await aliceE2ee.encryptGroupMessage(
          groupId: groupId,
          senderId: aliceId,
          plaintext: 'Pesan sah nol',
        );
        final valid1 = await aliceE2ee.encryptGroupMessage(
          groupId: groupId,
          senderId: aliceId,
          plaintext: 'Pesan sah satu',
        );

        // Buat tiruan dengan ciphertext korup tapi ditandatangani sah oleh signing key Alice
        Future<GroupMessageEnvelope> forgeBadCipher(
          GroupMessageEnvelope base,
        ) async {
          final corruptedBytes = base64Decode(base.ciphertextB64);
          corruptedBytes[0] ^= 0xFF;
          final badEnv = GroupMessageEnvelope(
            groupId: base.groupId,
            senderId: base.senderId,
            keyId: base.keyId,
            counter: base.counter,
            nonceB64: base.nonceB64,
            ciphertextB64: base64Encode(corruptedBytes),
            signatureB64: '',
          );
          final sig = await ed.sign(
            utf8.encode(badEnv.signaturePayload),
            keyPair: record.signingKeyPair,
          );
          return GroupMessageEnvelope(
            groupId: badEnv.groupId,
            senderId: badEnv.senderId,
            keyId: badEnv.keyId,
            counter: badEnv.counter,
            nonceB64: badEnv.nonceB64,
            ciphertextB64: badEnv.ciphertextB64,
            signatureB64: base64Encode(sig.bytes),
          );
        }

        // Skenario C (jump ke counter 1) dengan MAC rusak -> harus gagal & tidak menyimpan skipped key / memajukan counter
        final badCounter1 = await forgeBadCipher(valid1);
        await expectLater(
          () => bobE2ee.decryptGroupMessage(
            groupId: groupId,
            senderId: aliceId,
            envelope: badCounter1,
          ),
          throwsA(isA<GroupE2eeException>()),
        );
        final stateAfterJumpFail =
            await bobStore.getSenderState(groupId, aliceId, 1);
        expect(stateAfterJumpFail?.counter, 0);
        expect(await bobStore.getSkippedKeyCount(groupId, aliceId, 1), 0);

        // Skenario A (in-order counter 0) dengan MAC rusak -> counter harus tetap 0
        final badCounter0 = await forgeBadCipher(valid0);
        await expectLater(
          () => bobE2ee.decryptGroupMessage(
            groupId: groupId,
            senderId: aliceId,
            envelope: badCounter0,
          ),
          throwsA(isA<GroupE2eeException>()),
        );
        final stateAfterInOrderFail =
            await bobStore.getSenderState(groupId, aliceId, 1);
        expect(stateAfterInOrderFail?.counter, 0);

        // Pesan sah counter 0 dan counter 1 sesudahnya tetap dapat didekripsi normal
        expect(
          await bobE2ee.decryptGroupMessage(
            groupId: groupId,
            senderId: aliceId,
            envelope: valid0,
          ),
          'Pesan sah nol',
        );
        expect(
          await bobE2ee.decryptGroupMessage(
            groupId: groupId,
            senderId: aliceId,
            envelope: valid1,
          ),
          'Pesan sah satu',
        );
      },
    );

    test(
      'K-11: gerbang fallback PBKDF2 pada AegisMemoryGuardService menolak fallback pada mode rilis',
      () async {
        final service = AegisMemoryGuardService.instance;
        service.forceReleaseModeForTest = true;
        addTearDown(() => service.forceReleaseModeForTest = null);

        await expectLater(
          () => service.deriveVaultKey(
            passcode: '123456',
            salt: List<int>.filled(16, 42),
          ),
          throwsA(anything),
        );

        service.forceReleaseModeForTest = false;
        final slotId = await service.deriveVaultKey(
          passcode: '123456',
          salt: List<int>.filled(16, 42),
        );
        expect(slotId, isA<BigInt>());
        await service.zeroizeKey(slotId);
      },
    );
  });
}
