import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/aegis_safety_signature_service.dart';
import 'package:mekaar_chat/data/services/e2ee_key_trust_service.dart';
import 'package:mekaar_chat/data/services/e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_e2ee_service.dart';
import 'package:mekaar_chat/data/services/group_key_distribution_service.dart';
import 'package:mekaar_chat/data/services/group_sender_key_store.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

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
  SupabaseQueryBuilder from(String table) => profilesBuilder;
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

class _FakeDirectRepo extends Fake implements ChatRepository {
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
    final now = DateTime.now().toUtc();
    return Message(
      id: 'm1',
      roomId: roomId,
      senderId: 'alice',
      content: content,
      type: type,
      createdAt: now,
      updatedAt: now,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    AegisSafetySignatureService.instance.clearPinnedSessions();
  });

  group('Audit Kriptografi Gelombang 3 — K-01 Pinning Sesi SOS', () {
    test(
      'K-01: verifySessionPing menyematkan kunci sesi, menolak pergantian public_key di tengah sesi, dan menolak mismatch canonical_payload',
      () async {
        final sigService = AegisSafetySignatureService.instance;
        final ed = Ed25519();
        final aliceKp = await ed.newKeyPairFromSeed(List<int>.filled(32, 31));
        final attackerKp = await ed.newKeyPairFromSeed(List<int>.filled(32, 99));
        final alicePubB64 =
            base64Encode((await aliceKp.extractPublicKey()).bytes);
        final attackerPubB64 =
            base64Encode((await attackerKp.extractPublicKey()).bytes);

        const sessionId = 'sos-sess-001';
        const senderId = 'user-korban-1';
        final ts = DateTime.parse('2026-12-04T14:00:00Z');

        final canonical1 = AegisSafetySignatureService.buildCanonicalPayload(
          senderId: senderId,
          timestamp: ts,
          latitude: -6.200000,
          longitude: 106.816666,
          emergencyType: 'sos',
        );
        final sig1 = await ed.sign(utf8.encode(canonical1), keyPair: aliceKp);

        // Ping #1 valid dengan kunci sesi
        final res1 = await sigService.verifySessionPing(
          sessionId: sessionId,
          expectedSenderId: senderId,
          sessionPublicKeyB64: alicePubB64,
          ping: {
            'latitude': -6.200000,
            'longitude': 106.816666,
            'timestamp': ts.toIso8601String(),
            'signature': base64Encode(sig1.bytes),
            'public_key': alicePubB64,
            'canonical_payload': canonical1,
          },
        );
        expect(res1, isTrue);

        // Ping #2 membawa pasangan kunci penyerang (self-consistent) -> wajib ditolak!
        final canonicalSpoof =
            AegisSafetySignatureService.buildCanonicalPayload(
          senderId: senderId,
          timestamp: ts.add(const Duration(seconds: 10)),
          latitude: -6.250000,
          longitude: 106.900000,
          emergencyType: 'sos',
        );
        final sigSpoof = await ed.sign(
          utf8.encode(canonicalSpoof),
          keyPair: attackerKp,
        );
        final resSpoof = await sigService.verifySessionPing(
          sessionId: sessionId,
          expectedSenderId: senderId,
          sessionPublicKeyB64: null, // uji TOFU pin dari ping #1
          ping: {
            'latitude': -6.250000,
            'longitude': 106.900000,
            'timestamp': ts.add(const Duration(seconds: 10)).toIso8601String(),
            'signature': base64Encode(sigSpoof.bytes),
            'public_key': attackerPubB64,
            'canonical_payload': canonicalSpoof,
          },
        );
        expect(resSpoof, isFalse);

        // Ping #3 menggunakan kunci Alice sah tetapi canonical_payload berbeda dari kolom lat/lng DB -> wajib ditolak!
        final resMismatch = await sigService.verifySessionPing(
          sessionId: sessionId,
          expectedSenderId: senderId,
          sessionPublicKeyB64: alicePubB64,
          ping: {
            'latitude': -7.000000,
            'longitude': 110.000000,
            'timestamp': ts.toIso8601String(),
            'signature': base64Encode(sig1.bytes),
            'public_key': alicePubB64,
            'canonical_payload': canonical1,
          },
        );
        expect(resMismatch, isFalse);
      },
    );
  });

  group('Audit Kriptografi Gelombang 3 — K-09 & K-10 Trust Storage & Ed25519', () {
    test(
      'K-09: catatan trust disimpan di FlutterSecureStorage dan memigrasi kunci legacy SharedPreferences',
      () async {
        const ownerId = 'owner-k09';
        const peerId = 'peer-k09';
        final legacyKey = 'e2ee_key_trust_${ownerId}_$peerId';
        const fp = 'AAAA BBBB CCCC DDDD';

        SharedPreferences.setMockInitialValues({
          legacyKey: jsonEncode({
            'fingerprint': fp,
            'isVerified': true,
            'verifiedAtUtc': '2026-12-01T10:00:00Z',
          }),
        });

        final service = E2eeKeyTrustService.forTesting();
        final eval = await service.evaluatePeerFingerprint(
          ownerUserId: ownerId,
          peerUserId: peerId,
          currentFingerprint: fp,
        );

        expect(eval.isVerified, isTrue);

        // Harus telah berpindah ke FlutterSecureStorage & dihapus dari SharedPreferences
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString(legacyKey), isNull);
        final secureVal = await const FlutterSecureStorage().read(key: legacyKey);
        expect(secureVal, isNotNull);
        expect(jsonDecode(secureVal!)['fingerprint'], fp);
      },
    );

    test(
      'K-10: perubahan Ed25519 terdeteksi lewat SKDM & trust evaluation tanpa memicu false positive X25519',
      () async {
        const ownerId = 'bob-k10';
        const peerId = 'alice-k10';
        const groupId = 'grp-k10';
        const x25519Fp = '1111 2222 3333 4444';

        final ed = Ed25519();
        final kp1 = await ed.newKeyPairFromSeed(List<int>.filled(32, 41));
        final kp2 = await ed.newKeyPairFromSeed(List<int>.filled(32, 42));
        final pub1B64 = base64Encode((await kp1.extractPublicKey()).bytes);
        final pub2B64 = base64Encode((await kp2.extractPublicKey()).bytes);
        final edFp1 = E2eeService.getPublicKeyFingerprint(pub1B64);
        final edFp2 = E2eeService.getPublicKeyFingerprint(pub2B64);

        final trustService = E2eeKeyTrustService.forTesting();
        await trustService.markVerified(
          ownerUserId: ownerId,
          peerUserId: peerId,
          currentFingerprint: x25519Fp,
          currentEd25519Fingerprint: edFp1,
        );

        // Verifikasi awal cocok tanpa banner
        final okEval = await trustService.evaluatePeerFingerprint(
          ownerUserId: ownerId,
          peerUserId: peerId,
          currentFingerprint: x25519Fp,
          currentEd25519Fingerprint: edFp1,
        );
        expect(okEval.isVerified, isTrue);
        expect(okEval.hasEd25519Changed, isFalse);
        expect(okEval.shouldShowBanner, isFalse);

        // Simulasikan penerimaan SKDM setelah Alice rotasi Ed25519 ke kp2
        var activePubB64 = pub1B64;
        final aliceStore = InMemorySenderKeyStore();
        final bobStore = InMemorySenderKeyStore();
        final aliceE2ee = GroupE2eeService(
          store: aliceStore,
          initialIdentityKeyPair: kp2,
        );
        final bobE2ee = GroupE2eeService(
          store: bobStore,
          initialIdentityKeyPair: await ed.newKeyPairFromSeed(
            List<int>.filled(32, 55),
          ),
        );
        final aliceDist = GroupKeyDistributionService(
          groupE2eeService: aliceE2ee,
          chatRepository: _FakeDirectRepo(),
          senderKeyStore: aliceStore,
          identityKeyResolver: (_) async => activePubB64,
        );
        final bobDist = GroupKeyDistributionService(
          groupE2eeService: bobE2ee,
          chatRepository: _FakeDirectRepo(),
          senderKeyStore: bobStore,
          identityKeyResolver: (_) async => activePubB64,
          membershipVerifier: (_, _, _) async => true,
        );
        // Cache kunci identitas lama kp1 lebih dulu
        bobDist.cacheUserIdentityKey(peerId, pub1B64);
        activePubB64 = pub2B64;

        final record = await aliceE2ee.generateSenderKey(groupId, keyId: 1);
        final skdm = await aliceDist.buildSignedSkdm(record, peerId);
        expect(
          await bobDist.verifyAndProcessSkdm(
            skdm,
            expectedSenderId: peerId,
            currentUserId: ownerId,
          ),
          isTrue,
        );

        // Evaluasi berikutnya menunjukkan Ed25519 berubah sementara X25519 tetap verified
        final changedEval = await trustService.evaluatePeerFingerprint(
          ownerUserId: ownerId,
          peerUserId: peerId,
          currentFingerprint: x25519Fp,
          currentEd25519Fingerprint: edFp2,
        );
        expect(changedEval.status, PeerKeyTrustStatus.verified);
        expect(changedEval.hasEd25519Changed, isTrue);
        expect(changedEval.shouldShowBanner, isTrue);
        expect(changedEval.previousEd25519Fingerprint, edFp1);
        expect(changedEval.currentEd25519Fingerprint, edFp2);

        // Akui perubahan -> banner tertutup
        await trustService.acknowledgeKeyChange(
          ownerUserId: ownerId,
          peerUserId: peerId,
          currentFingerprint: x25519Fp,
          currentEd25519Fingerprint: edFp2,
        );
        final ackedEval = await trustService.evaluatePeerFingerprint(
          ownerUserId: ownerId,
          peerUserId: peerId,
          currentFingerprint: x25519Fp,
          currentEd25519Fingerprint: edFp2,
        );
        expect(ackedEval.shouldShowBanner, isFalse);
      },
    );
  });

  group('Audit Kriptografi Gelombang 3 — K-04 Fase 2 Penghapusan Verifier Server & Hard-Reject', () {
    test(
      'K-04 Fase 2: setPIN & setDuressPIN hanya sinkron boolean has_pin/duress_enabled tanpa mengunggah hash ke profiles',
      () async {
        const userId = '33333333-3333-4333-8333-333333333333';
        final fakeSupabase = _FakeSupabaseService(userId);
        final authRepo = AuthRepository(fakeSupabase);

        await authRepo.setPIN('135790');
        await authRepo.setDuressPIN('246801');

        expect(fakeSupabase.profileUpdates, isNotEmpty);
        for (final update in fakeSupabase.profileUpdates) {
          expect(update.containsKey('pin_hash'), isFalse);
          expect(update.containsKey('duress_pin_hash'), isFalse);
        }
        expect(
          fakeSupabase.profileUpdates.any((u) => u['has_pin'] == true),
          isTrue,
        );
        expect(
          fakeSupabase.profileUpdates.any((u) => u['duress_enabled'] == true),
          isTrue,
        );

        expect(await authRepo.validatePIN('135790'), isTrue);
        expect(await authRepo.validateDuressPIN('246801'), isTrue);
        expect(await authRepo.isDuressEnabled(), isTrue);
      },
    );

    test(
      'K-04 Fase 2: validatePIN, validateDuressPIN, dan validateDecoyPIN menolak keras hash SHA-256 legacy tanpa salt',
      () async {
        const userId = '44444444-4444-4444-8444-444444444444';
        const pin = '112233';
        final legacySha256 = crypto.sha256.convert(utf8.encode(pin)).toString();

        SharedPreferences.setMockInitialValues({
          'last_local_auth_user_id': userId,
        });
        FlutterSecureStorage.setMockInitialValues({
          'pin_hash': legacySha256,
          'duress_pin_hash': legacySha256,
          'decoy_pin_hash': legacySha256,
        });

        final fakeSupabase = _FakeSupabaseService(userId);
        final authRepo = AuthRepository(fakeSupabase);

        expect(await authRepo.hasLegacyUnsaltedPinHash(), isTrue);
        expect(await authRepo.validatePIN(pin), isFalse);
        expect(await authRepo.validateDuressPIN(pin), isFalse);
        expect(await authRepo.validateDecoyPIN(pin), isFalse);
      },
    );

    test(
      'K-04 Fase 2: isPINSet mengembalikan false pada perangkat baru tanpa fallback server pin_hash',
      () async {
        const userId = '55555555-5555-4555-8555-555555555555';
        final fakeSupabase = _FakeSupabaseService(userId);
        final authRepo = AuthRepository(fakeSupabase);

        expect(await authRepo.isPINSet(), isFalse);
        expect(await authRepo.isDuressEnabled(), isFalse);
      },
    );
  });
}
