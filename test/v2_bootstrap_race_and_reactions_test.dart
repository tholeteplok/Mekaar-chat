import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';

class _FakeBridge extends Fake implements ProtocolV2NativeBridge {
  int initCalls = 0;

  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async {
    initCalls++;
    await Future<void>.delayed(const Duration(milliseconds: 25));
    return BigInt.one;
  }

  @override
  Future<void> closeEngine({
    required BigInt handleId,
    required BigInt? masterKeySlotId,
  }) async {}

  @override
  Future<bool> needsFallbackRotation({required BigInt handleId}) async => false;

  @override
  Future<String> refillPrekeysJson({
    required BigInt handleId,
    required String deviceId,
    required int targetCount,
  }) async =>
      jsonEncode({'olm_one_time_keys': const []});

  @override
  Future<String> exportSignedBundleJson({
    required BigInt handleId,
    required String deviceId,
    required int deviceEpoch,
  }) async =>
      jsonEncode({
        'serial': 1,
        'device_epoch': deviceEpoch,
        'identity': {
          'x25519': List<int>.filled(32, 1),
          'ed25519': List<int>.filled(32, 2),
        },
        'pq_pk': List<int>.filled(32, 3),
        'signature': List<int>.filled(64, 4),
      });

  @override
  Future<void> markPrekeysPublished({required BigInt handleId}) async {}
}

class _FakeTransport extends Fake implements ProtocolV2RemoteTransport {
  int currentEpoch = 1;
  int epochFetchCalls = 0;
  int? lastPublishedEpoch;
  bool failFirstPublish = false;

  @override
  Future<int> fetchActiveDeviceEpoch(String deviceId) async {
    epochFetchCalls++;
    return currentEpoch;
  }

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async => {
        'olm_otk_count': 0,
        'bundle_serial': null,
      };

  @override
  Future<void> publishPrekeyBundle({
    required String deviceId,
    required int deviceEpoch,
    required int bundleSerial,
    required String identityX25519,
    required String identityEd25519,
    required String pqPk,
    required String bundleSignature,
    required List<Map<String, String>> olmOtks,
    required List<Map<String, String>> pqOpks,
    Map<String, String>? olmFallback,
  }) async {
    lastPublishedEpoch = deviceEpoch;
    if (failFirstPublish) {
      failFirstPublish = false;
      throw StateError('simulated rollback 42501');
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('v2_bootstrap_race_and_reactions', () {
    test(
      'ensureInitialized single-flight hanya membuka engine Rust 1x saat dipanggil paralel',
      () async {
        final bridge = _FakeBridge();
        final transport = _FakeTransport();
        final service = ProtocolV2Service(
          bridge: bridge,
          transport: transport,
        )..protocolV2EnabledOverride = true;

        await Future.wait([
          service.ensureInitialized(userId: 'u1', dbPath: '/tmp/u1.redb'),
          service.ensureInitialized(userId: 'u1', dbPath: '/tmp/u1.redb'),
        ]);

        expect(bridge.initCalls, 1);
        expect(service.isEngineReady, isTrue);
      },
    );

    test(
      'retryBootstrap menyegarkan deviceEpoch dari server alih-alih memakai epoch basi',
      () async {
        final bridge = _FakeBridge();
        final transport = _FakeTransport()
          ..currentEpoch = 1
          ..failFirstPublish = true;
        final service = ProtocolV2Service(
          bridge: bridge,
          transport: transport,
        )..protocolV2EnabledOverride = true;

        await expectLater(
          service.bootstrapSession(
            userId: 'u1',
            dbPath: '/tmp/u1.redb',
            deviceId: 'dev-1',
            deviceEpoch: 1,
          ),
          throwsStateError,
        );
        expect(service.bootstrapStateNotifier.value.hasFailed, isTrue);
        expect(transport.lastPublishedEpoch, 1);

        // Server sudah naik ke epoch 2 sebelum user menekan "Coba Lagi"
        transport.currentEpoch = 2;
        final ok = await service.retryBootstrap();

        expect(ok, isTrue);
        expect(service.bootstrapStateNotifier.value.isReady, isTrue);
        expect(transport.epochFetchCalls, 1);
        expect(transport.lastPublishedEpoch, 2);
      },
    );

    test(
      'isDecryptedCacheUsableForMessage mempertahankan plaintext pada reaksi emoji namun membatalkan pada edit atau lokasi',
      () {
        final t1 = DateTime.parse('2026-12-22T15:00:00Z');
        final t2 = DateTime.parse('2026-12-22T15:05:00Z');

        final reactedMsg = Message(
          id: 'm1',
          roomId: 'r1',
          senderId: 'peer',
          content: '{"header":{"v":2},"ciphertext":"abc"}',
          type: MessageType.text,
          isEncrypted: true,
          encryptionVersion: 2,
          reactions: const {
            '👍': ['u1'],
          },
          createdAt: t1,
          updatedAt: t2,
        );

        // Ciphertext sama, updated_at naik karena reaksi -> tetap pakai cache
        expect(
          ChatRepository.isDecryptedCacheUsableForMessage(
            incoming: reactedMsg,
            cachedPlaintext: 'Halo bro',
            cachedUpdatedAt: t1,
            cachedCiphertext: '{"header":{"v":2},"ciphertext":"abc"}',
          ),
          isTrue,
        );

        // Pasca restart (cachedCiphertext null), tidak edited & bukan lokasi -> tetap pakai SQLite
        expect(
          ChatRepository.isDecryptedCacheUsableForMessage(
            incoming: reactedMsg,
            cachedPlaintext: 'Halo bro',
            cachedUpdatedAt: t1,
          ),
          isTrue,
        );

        // Pesan benar-benar diedit (editedAt != null) & ciphertext berubah -> wajib re-dekripsi
        final editedMsg = reactedMsg.copyWith(
          content: '{"header":{"v":2},"ciphertext":"def"}',
          editedAt: t2,
        );
        expect(
          ChatRepository.isDecryptedCacheUsableForMessage(
            incoming: editedMsg,
            cachedPlaintext: 'Halo bro',
            cachedUpdatedAt: t1,
            cachedCiphertext: '{"header":{"v":2},"ciphertext":"abc"}',
          ),
          isFalse,
        );

        // Pembaruan live location dengan updated_at lebih baru -> wajib re-dekripsi
        final locMsg = reactedMsg.copyWith(
          type: MessageType.location,
          content: '{"header":{"v":2},"ciphertext":"loc2"}',
        );
        expect(
          ChatRepository.isDecryptedCacheUsableForMessage(
            incoming: locMsg,
            cachedPlaintext: '{"lat":1}',
            cachedUpdatedAt: t1,
            cachedCiphertext: '{"header":{"v":2},"ciphertext":"loc1"}',
          ),
          isFalse,
        );

        // Pesan belum terdekripsi / sentinel pending / undecryptable -> wajib false
        for (final invalid in [
          null,
          '',
          E2eeService.undecryptableSentinel,
          GroupE2eeService.pendingKeySentinel,
          GroupE2eeService.unrecoverableCounterSentinel,
          GroupE2eeService.undecryptableSentinel,
        ]) {
          expect(
            ChatRepository.isDecryptedCacheUsableForMessage(
              incoming: reactedMsg,
              cachedPlaintext: invalid,
              cachedUpdatedAt: t1,
              cachedCiphertext: '{"header":{"v":2},"ciphertext":"abc"}',
            ),
            isFalse,
            reason: 'Expected false for cachedPlaintext=$invalid',
          );
        }
      },
    );

    test(
      'interleaving retryBootstrap paralel berbagi single-flight lock yang sama',
      () async {
        final bridge = _FakeBridge();
        final transport = _FakeTransport()
          ..currentEpoch = 1
          ..failFirstPublish = true;
        final service = ProtocolV2Service(
          bridge: bridge,
          transport: transport,
        )..protocolV2EnabledOverride = true;

        await expectLater(
          service.bootstrapSession(
            userId: 'u1',
            dbPath: '/tmp/u1.redb',
            deviceId: 'dev-1',
            deviceEpoch: 1,
          ),
          throwsStateError,
        );

        transport.currentEpoch = 2;
        final results = await Future.wait([
          service.retryBootstrap(),
          service.retryBootstrap(),
        ]);

        expect(results, [true, true]);
        expect(bridge.initCalls, 1);
        expect(transport.epochFetchCalls, 1);
        expect(transport.lastPublishedEpoch, 2);
        expect(service.bootstrapStateNotifier.value.isReady, isTrue);
      },
    );
  });
}
