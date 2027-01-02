import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:logger/logger.dart';

import '../../core/storage/mekaar_secure_storage.dart';
import '../models/group_sender_key_models.dart';
import 'e2ee_storage_state.dart';
import 'group_sender_key_store.dart';
import 'supabase_service.dart';
import '../../features/auth/services/new_device_clean_slate_service.dart';

export 'e2ee_storage_state.dart';

class _ChainLockWaiter {
  final Completer<void> grant = Completer<void>();
  bool timedOut = false;
}

class _ChainLockQueue {
  bool locked = false;
  final List<_ChainLockWaiter> waiters = [];
}

/// Pengecualian dasar untuk kesalahan kriptografi obrolan grup E2EE.
class GroupE2eeException implements Exception {
  final String message;
  final Object? cause;

  const GroupE2eeException(this.message, [this.cause]);

  @override
  String toString() =>
      'GroupE2eeException: $message${cause != null ? ' ($cause)' : ''}';
}

/// Dilempar saat tanda tangan digital Ed25519 pengirim gagal diverifikasi.
class GroupE2eeSignatureException extends GroupE2eeException {
  const GroupE2eeSignatureException(super.message, [super.cause]);
}

/// Dilempar saat counter pesan melompat melebihi batas keras MAX_SKIPPED_KEYS (1.000).
class GroupE2eeMaxSkippedKeysExceededException extends GroupE2eeException {
  const GroupE2eeMaxSkippedKeysExceededException(super.message);
}

/// Dilempar saat pesan terdeteksi sebagai replay attack atau kuncinya sudah dihapus/hilang.
class GroupE2eeReplayOrMissingKeyException extends GroupE2eeException {
  const GroupE2eeReplayOrMissingKeyException(super.message);
}

/// Dilempar saat state sender key dari pengirim belum ada di perangkat lokal (perlu SKDM).
class GroupE2eeMissingSenderStateException extends GroupE2eeException {
  final String groupId;
  final String senderId;
  final int keyId;

  const GroupE2eeMissingSenderStateException({
    required this.groupId,
    required this.senderId,
    required this.keyId,
    required String message,
  }) : super(message);
}

/// Engine Kriptografi E2EE Obrolan Grup berbasis Signal Sender Keys (Dart Murni).
///
/// Spesifikasi:
/// - Cipher: XChaCha20-Poly1305 (24-byte nonce, 16-byte Poly1305 MAC).
/// - Ratchet: HKDF-SHA256 untuk message key (`mekaar-sk-msg`) dan chain key berikutnya (`mekaar-sk-next`).
/// - Signing: Ed25519 digital signature terikat pada canonical AAD + Ciphertext.
/// - Hard Limit: `maxSkippedKeys = 1000` per rantai pengirim.
/// Hasil rotasi sender key berbasis CAS (C1).
class SenderKeyCasResult {
  final SenderKeyRecord record;
  final bool won;

  const SenderKeyCasResult({required this.record, required this.won});
}

class GroupE2eeService {
  GroupE2eeService({
    SenderKeyStore? store,
    FlutterSecureStorage? secureStorage,
    SupabaseService? supabaseService,
    SimpleKeyPair? initialIdentityKeyPair,
  })  : _store = store ?? SqlCipherSenderKeyStore.instance,
        _secureStorage = secureStorage ?? MekaarSecureStorage.instance,
        _supabase = supabaseService ?? SupabaseService(),
        _identityKeyPair = initialIdentityKeyPair,
        _hasInjectedIdentityKey = initialIdentityKeyPair != null;

  static final GroupE2eeService instance = GroupE2eeService();

  /// Sentinel penanda bahwa pesan grup terenkripsi sedang menunggu distribusi Sender Key (SKDM).
  static const String pendingKeySentinel = '[mekaar_group_pending_key]';

  /// Sentinel penanda bahwa counter pesan grup sudah dilewati oleh rantai pengirim
  /// sehingga tidak dapat dipulihkan lagi secara jujur (riwayat chain key tidak disimpan).
  static const String unrecoverableCounterSentinel =
      '[mekaar_group_unrecoverable_counter]';

  /// Sentinel penanda bahwa pesan grup terenkripsi gagal didekripsi (rusak/kunci musnah).
  static const String undecryptableSentinel = '[mekaar_group_undecryptable]';

  /// Teks balasan kanonis di grup untuk meminta pengirim mengirim ulang pesan
  /// lama yang counter-nya sudah terlewati (tanpa payload kontrol JSON baru).
  static const String groupResendRequestText =
      'Mohon kirim ulang pesan ini — kunci enkripsi perangkat sempat terlewat.';

  /// Memeriksa apakah teks pesan merupakan penanda sedang menunggu kunci.
  static bool isPendingKey(String? text) => text == pendingKeySentinel;

  /// Memeriksa apakah pesan terenkripsi lama tidak dapat dipulihkan karena counter terlewati.
  static bool isUnrecoverableCounter(String? text) =>
      text == unrecoverableCounterSentinel;

  /// Memeriksa apakah teks pesan gagal didekripsi secara permanen.
  static bool isUndecryptable(String? text) =>
      text == undecryptableSentinel ||
      text == pendingKeySentinel ||
      text == unrecoverableCounterSentinel;
  static final Logger _logger = Logger();

  final SenderKeyStore _store;
  final FlutterSecureStorage _secureStorage;
  final SupabaseService _supabase;

  /// Batas maksimal penyimpanan skipped message keys per pengirim (anti-OOM).
  static const int maxSkippedKeys = 1000;

  /// Batas maksimal pesan dalam satu rantai sender key sebelum dirotasi (Brief §4.4, D3).
  static const int rotationMaxMessages = 5000;

  /// Batas maksimal usia rantai sender key dalam hari sebelum dirotasi (Brief §4.4, D3).
  static const int rotationMaxDays = 30;

  /// Prefix kunci penyimpanan seed Ed25519 identitas di secure storage.
  static const String _storageKeyPrefix = 'e2ee_ed25519_identity_seed_v1_';

  /// Info HKDF untuk menurunkan kunci pesan per counter.
  static const String infoMessageKey = 'mekaar-sk-msg';

  /// Info HKDF untuk meratchet kunci rantai ke depan.
  static const String infoChainNext = 'mekaar-sk-next';

  final Hkdf _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final Xchacha20 _cipher = Xchacha20.poly1305Aead();
  final Ed25519 _ed25519 = Ed25519();
  final Random _secureRandom = Random.secure();

  SimpleKeyPair? _identityKeyPair;
  String? _identityKeyUserId;
  bool _hasInjectedIdentityKey;

  @visibleForTesting
  FlutterSecureStorage? secureStorageOverrideForTest;

  bool get hasSecureStorageOverride => secureStorageOverrideForTest != null;

  FlutterSecureStorage get _effectiveStorage =>
      secureStorageOverrideForTest ?? _secureStorage;

  @visibleForTesting
  void resetForTest() {
    clearSession();
    secureStorageOverrideForTest = null;
  }

  /// Serialisasi akses baca-ubah-tulis pada rantai kunci berbasis antrean FIFO
  /// ber-timeout agar tidak korup dan tidak pernah membeku selamanya (C23 / R8).
  final Map<String, _ChainLockQueue> _chainLockQueues = {};

  @visibleForTesting
  Duration? lockTimeoutOverride;

  static const Duration _defaultChainLockTimeout = Duration(seconds: 15);

  Future<T> _withChainLock<T>(
      String lockKey, Future<T> Function() action) async {
    final timeout = lockTimeoutOverride ?? _defaultChainLockTimeout;
    final queue = _chainLockQueues.putIfAbsent(lockKey, _ChainLockQueue.new);
    if (!queue.locked) {
      queue.locked = true;
    } else {
      final waiter = _ChainLockWaiter();
      queue.waiters.add(waiter);
      try {
        await waiter.grant.future.timeout(timeout);
      } on TimeoutException {
        // C23: grant yang sudah terlanjur diberikan berarti kepemilikan
        // sudah berpindah ke waiter ini; lanjutkan aksi, jangan lempar
        // (melempar membekukan antrean: locked=true tanpa pemegang).
        if (!waiter.grant.isCompleted) {
          waiter.timedOut = true;
          queue.waiters.remove(waiter);
          throw TimeoutException(
            'Antrean kunci grup sedang sibuk. Silakan coba lagi.',
            timeout,
          );
        }
      }
    }

    var released = false;
    void release() {
      if (released) return;
      released = true;
      while (queue.waiters.isNotEmpty) {
        final next = queue.waiters.removeAt(0);
        if (!next.timedOut && !next.grant.isCompleted) {
          // Kepemilikan berpindah; locked tetap true.
          next.grant.complete();
          return;
        }
      }
      queue.locked = false;
      if (identical(_chainLockQueues[lockKey], queue)) {
        _chainLockQueues.remove(lockKey);
      }
    }

    final actionFuture = Future<T>.sync(action);
    try {
      final result = await actionFuture.timeout(timeout);
      release();
      return result;
    } on TimeoutException {
      // C23: timeout pemanggil tidak melepas lock selama aksi lama masih
      // mutasi rantai; pelepasan menunggu aksi selesai. Waiter lain
      // ber-timeout akuisisi sendiri sehingga tidak membeku selamanya.
      unawaited(
        actionFuture.then<void>(
          (_) => release(),
          onError: (Object e, StackTrace st) => release(),
        ),
      );
      rethrow;
    } catch (_) {
      release();
      rethrow;
    }
  }

  /// Hook uji perilaku lock rantai (C23): menjalankan [action] di lock yang sama.
  @visibleForTesting
  Future<T> runWithChainLockForTest<T>(
    String lockKey,
    Future<T> Function() action,
  ) =>
      _withChainLock(lockKey, action);

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  String _getStorageKey(String? userId) {
    final effectiveId = userId ?? _supabase.currentUserId ?? 'default_user';
    return '$_storageKeyPrefix$effectiveId';
  }

  /// Memeriksa apakah sebuah sender key record telah melampaui ambang batas rotasi berkala.
  static bool needsKeyRotation(SenderKeyRecord record, {DateTime? now}) {
    final currentTime = now ?? DateTime.now().toUtc();
    if (record.counter >= rotationMaxMessages) return true;
    if (currentTime.difference(record.createdAt).inDays >= rotationMaxDays)
      return true;
    return false;
  }

  /// Memeriksa keberadaan seed identitas Ed25519 lokal secara tri-state:
  /// - [LocalIdentityStorageState.present]: ada & valid (32 byte).
  /// - [LocalIdentityStorageState.provenAbsent]: terbukti tidak ada (kosong/null).
  /// - [LocalIdentityStorageState.error]: error baca storage atau data korup.
  Future<LocalIdentityStorageState> checkLocalEd25519IdentityState({
    String? userId,
  }) async {
    final storageKey = _getStorageKey(userId);
    final String? raw;
    try {
      raw = await _effectiveStorage.read(key: storageKey);
    } catch (e) {
      _logger.w('Gagal memeriksa state ed25519 identity key: $e');
      return LocalIdentityStorageState.error;
    }
    if (raw == null || raw.isEmpty) {
      return LocalIdentityStorageState.provenAbsent;
    }
    try {
      final seed = base64Decode(raw);
      return seed.length == 32
          ? LocalIdentityStorageState.present
          : LocalIdentityStorageState.error;
    } catch (_) {
      return LocalIdentityStorageState.error;
    }
  }

  /// Mengambil atau memuat pasangan kunci identitas Ed25519 persisten dari secure storage.
  /// Jika terbukti belum ada (`provenAbsent`), membuat seed 32-byte acak baru dan
  /// menyimpannya secara aman. Error baca/data korup/gagal tulis bersifat
  /// fail-closed ([E2eeStorageReadException]) — DILARANG merotasi atau menimpa server.
  Future<SimpleKeyPair> getOrGenerateIdentityKeyPair({
    String? userId,
    bool allowDuringPendingCleanSlate = false,
  }) async {
    final storageKey = _getStorageKey(userId);
    // C28 / R10: gerbang SEBELUM cache — identitas Ed25519 ter-cache dari
    // sesi/akun sebelumnya tidak boleh lolos saat clean-slate tertunda.
    if (!allowDuringPendingCleanSlate) {
      final effectiveUid = userId ?? _supabase.currentUserId;
      if (effectiveUid != null && effectiveUid.isNotEmpty) {
        final slate = NewDeviceCleanSlateService.instance;
        final skip = identical(this, GroupE2eeService.instance)
            ? await slate.shouldSkipBackgroundIdentityInit(effectiveUid)
            : (slate.isOnboardingArmed(effectiveUid) ||
                await slate.hasPendingCleanSlate(effectiveUid));
        if (skip) {
          throw E2eeStorageReadException(
            'Inisialisasi identitas grup ditahan sampai pemeriksaan perangkat baru selesai.',
          );
        }
      }
    }
    if (_identityKeyPair != null &&
        (_hasInjectedIdentityKey || _identityKeyUserId == storageKey)) {
      return _identityKeyPair!;
    }

    final String? raw;
    try {
      raw = await _effectiveStorage.read(key: storageKey);
    } catch (e) {
      _logger.e(
        'Gagal membaca ed25519 identity key dari secure storage (fail-closed)',
        error: e,
      );
      throw E2eeStorageReadException(
        'Gagal membaca kunci identitas Ed25519 dari penyimpanan aman.',
        e,
      );
    }

    if (raw != null && raw.isNotEmpty) {
      try {
        final seed = base64Decode(raw);
        if (seed.length != 32) {
          throw const FormatException('Panjang seed Ed25519 tidak valid');
        }
        _identityKeyPair = await _ed25519.newKeyPairFromSeed(seed);
        _identityKeyUserId = storageKey;
        return _identityKeyPair!;
      } catch (e) {
        _logger.e(
          'Data ed25519 identity key lokal korup (fail-closed, tidak dirotasi)',
          error: e,
        );
        throw E2eeStorageReadException(
          'Data kunci identitas Ed25519 lokal rusak; tidak dirotasi otomatis.',
          e,
        );
      }
    }

    // Identitas terbukti tidak ada (provenAbsent): buat seed 32-byte acak baru.
    final seed = Uint8List(32);
    for (int i = 0; i < 32; i++) {
      seed[i] = _secureRandom.nextInt(256);
    }

    try {
      await _effectiveStorage.write(key: storageKey, value: base64Encode(seed));
    } catch (e) {
      _logger.e(
        'Gagal menyimpan ed25519 identity seed ke secure storage (fail-closed)',
        error: e,
      );
      throw E2eeStorageReadException(
        'Gagal menyimpan kunci identitas Ed25519 baru ke penyimpanan aman.',
        e,
      );
    }

    _identityKeyPair = await _ed25519.newKeyPairFromSeed(seed);
    _identityKeyUserId = storageKey;
    return _identityKeyPair!;
  }

  /// Mengambil byte kunci publik Ed25519 untuk verifikasi tanda tangan identitas.
  Future<List<int>> getIdentityPublicKey({
    String? userId,
    bool allowDuringPendingCleanSlate = false,
  }) async {
    final pair = await getOrGenerateIdentityKeyPair(
      userId: userId,
      allowDuringPendingCleanSlate: allowDuringPendingCleanSlate,
    );
    final pub = await pair.extractPublicKey();
    return pub.bytes;
  }

  /// Membersihkan cache kunci identitas Ed25519 dari RAM saat logout.
  void clearSession() {
    _identityKeyPair = null;
    _identityKeyUserId = null;
    _hasInjectedIdentityKey = false;
  }

  /// Menghapus & membuat ulang kunci identitas Ed25519 (saat reset PIN / reset paksa E2EE).
  Future<void> resetIdentity({
    String? userId,
    bool allowDuringPendingCleanSlate = false,
  }) async {
    _identityKeyPair = null;
    _identityKeyUserId = null;
    _hasInjectedIdentityKey = false;
    final storageKey = _getStorageKey(userId);
    try {
      await _effectiveStorage.delete(key: storageKey);
    } catch (_) {}
    await getOrGenerateIdentityKeyPair(
      userId: userId,
      allowDuringPendingCleanSlate: allowDuringPendingCleanSlate,
    );
  }

  /// Menghapus permanen seed identitas Ed25519 milik [userId] dari secure
  /// storage tanpa membuat ulang kunci baru (dipakai saat hapus akun, HA-08).
  Future<void> deleteLocalIdentity({String? userId}) async {
    _identityKeyPair = null;
    _identityKeyUserId = null;
    _hasInjectedIdentityKey = false;
    final storageKey = _getStorageKey(userId);
    await _secureStorage
        .delete(key: storageKey)
        .timeout(const Duration(seconds: 2));
  }

  /// Batas atas positif 31-bit aman untuk `keyId` sender key.
  static const int maxSafeKeyId = 0x7FFFFFFF;

  /// Batas jumlah state sender key terakhir per `(groupId, senderId)` yang dipertahankan.
  static const int maxRetainedSenderStates = 3;

  /// Menghasilkan `keyId` acak positif 31-bit (`1 .. 0x7FFFFFFF`) memakai `Random.secure()`.
  int _generateRandomPositiveKeyId({int? excludeKeyId}) {
    for (int i = 0; i < 8; i++) {
      final candidate = _secureRandom.nextInt(maxSafeKeyId) + 1;
      if (candidate > 0 && candidate != excludeKeyId) {
        return candidate;
      }
    }
    return excludeKeyId == 1 ? 2 : 1;
  }

  /// Menghitung `keyId` berikutnya untuk rotasi/rekey dari [existingKeyId].
  /// Jika mendekati batas integer aman, pilih `keyId` acak positif yang tidak sama.
  static int nextRotationKeyId(int? existingKeyId, {Random? random}) {
    if (existingKeyId != null &&
        existingKeyId > 0 &&
        existingKeyId < maxSafeKeyId - 1) {
      return existingKeyId + 1;
    }
    final rng = random ?? Random.secure();
    for (int i = 0; i < 8; i++) {
      final candidate = rng.nextInt(maxSafeKeyId) + 1;
      if (candidate > 0 && candidate != existingKeyId) {
        return candidate;
      }
    }
    return existingKeyId == 1 ? 2 : 1;
  }

  Future<SenderKeyRecord> _buildCandidateSenderKeyRecord(
    String groupId, {
    int? keyId,
  }) async {
    final effectiveKeyId = (keyId != null && keyId > 0)
        ? keyId
        : _generateRandomPositiveKeyId();
    final chainKey = Uint8List(32);
    for (int i = 0; i < 32; i++) {
      chainKey[i] = _secureRandom.nextInt(256);
    }

    final keyPair = await _ed25519.newKeyPair();
    final pubKey = await keyPair.extractPublicKey();

    final now = DateTime.now().toUtc();
    return SenderKeyRecord(
      groupId: groupId,
      keyId: effectiveKeyId,
      chainKey: chainKey,
      signingKeyPair: keyPair,
      signingPublicKeyBytes: pubKey.bytes,
      counter: 0,
      createdAt: now,
      updatedAt: now,
      ledgerCutoverRequired: false,
    );
  }

  Future<SenderKeyRecord> _generateSenderKeyUnlocked(
    String groupId, {
    int? keyId,
  }) async {
    final record = await _buildCandidateSenderKeyRecord(groupId, keyId: keyId);
    await _store.saveOurSenderKey(record);
    _logger.d(
      'Sender key baru digenerate untuk grup $groupId (keyId: ${record.keyId})',
    );
    return record;
  }

  /// Rotasi sender key berbasis CAS (C1/C5): kandidat dibuat tanpa disimpan,
  /// lalu disimpan hanya lewat `trySaveOurSenderKeyCas`. Kalah CAS mengembalikan
  /// record pemenang (atau melempar bila pemenang absen/error baca).
  Future<SenderKeyCasResult> rotateOurSenderKeyCas(
    String groupId, {
    required SenderKeyRecord? expected,
  }) {
    return _withChainLock('enc:$groupId', () async {
      final nextKeyId = nextRotationKeyId(expected?.keyId);
      final candidate = await _buildCandidateSenderKeyRecord(
        groupId,
        keyId: nextKeyId,
      );
      final won = await _store.trySaveOurSenderKeyCas(
        expected: expected,
        next: candidate,
      );
      if (won) {
        _logger.d(
          'Sender key CAS menang untuk grup $groupId (keyId: ${candidate.keyId})',
        );
        return SenderKeyCasResult(record: candidate, won: true);
      }
      final winner = await _store.getOurSenderKeyStrict(groupId);
      if (winner == null) {
        throw StateError(
          'CAS rotasi sender key kalah untuk grup $groupId tetapi record pemenang tidak ditemukan.',
        );
      }
      return SenderKeyCasResult(record: winner, won: false);
    });
  }

  Future<SenderKeyRecord> _getOrGenerateOurSenderKeyUnlocked(
    String groupId,
  ) async {
    final existing = await _store.getOurSenderKeyStrict(groupId);
    if (existing != null) return existing;
    final candidate = await _buildCandidateSenderKeyRecord(
      groupId,
      keyId: _generateRandomPositiveKeyId(),
    );
    final won = await _store.trySaveOurSenderKeyCas(
      expected: null,
      next: candidate,
    );
    if (won) {
      _logger.d(
        'Sender key baru digenerate (CAS) untuk grup $groupId (keyId: ${candidate.keyId})',
      );
      return candidate;
    }
    final winner = await _store.getOurSenderKeyStrict(groupId);
    if (winner == null) {
      throw StateError(
        'Insert-if-absent sender key kalah untuk grup $groupId tetapi record pemenang tidak ditemukan.',
      );
    }
    return winner;
  }

  /// Menghasilkan pasangan sender key aktif baru untuk akun kita di suatu grup.
  /// Dipanggil saat membuat grup, saat pertama kali mengirim pesan, atau saat rotasi/rekey.
  /// Jika [keyId] tidak diberikan, dipilih integer acak positif 31-bit.
  Future<SenderKeyRecord> generateSenderKey(String groupId, {int? keyId}) {
    return _withChainLock(
      'enc:$groupId',
      () => _generateSenderKeyUnlocked(groupId, keyId: keyId),
    );
  }

  /// Membaca atau menginisialisasi sender key aktif kita untuk suatu grup.
  Future<SenderKeyRecord> getOrGenerateOurSenderKey(String groupId) {
    return _withChainLock(
      'enc:$groupId',
      () => _getOrGenerateOurSenderKeyUnlocked(groupId),
    );
  }

  /// Mendaftarkan atau memperbarui state sender key anggota lain (misal dari SKDM yang diterima).
  /// Mengembalikan [SenderKeyRegistrationResult] agar konflik kunci tanda tangan
  /// tidak pernah dianggap sukses pasang secara diam-diam.
  Future<SenderKeyRegistrationResult> registerSenderKeyState({
    required String groupId,
    required String senderId,
    required int keyId,
    required List<int> chainKey,
    required List<int> signingPublicKeyBytes,
    int counter = 0,
  }) {
    if (keyId <= 0 || counter < 0) {
      throw const GroupE2eeException('keyId atau counter SKDM tidak valid');
    }
    if (chainKey.length != 32 || signingPublicKeyBytes.length != 32) {
      throw const GroupE2eeException(
        'Panjang chainKey atau signingPublicKey SKDM tidak valid',
      );
    }

    return _withChainLock('dec:$groupId:$senderId:$keyId', () async {
      final existing = await _store.getSenderState(groupId, senderId, keyId);
      if (existing != null) {
        if (!_bytesEqual(
          existing.signingPublicKeyBytes,
          signingPublicKeyBytes,
        )) {
          _logger.w(
            'Konflik signingPublicKey berbeda untuk $senderId '
            'di grup $groupId (keyId: $keyId); state lama dipertahankan.',
          );
          return SenderKeyRegistrationResult.signingKeyConflict;
        }

        // State existing berada pada posisi rantai lebih awal atau sama:
        // pertahankan agar kemampuan menurunkan counter existing..incoming-1 tidak hilang.
        if (existing.counter <= counter) {
          _logger.d(
            'Mempertahankan sender state lebih awal/sama untuk $senderId '
            '(keyId: $keyId, existingCounter: ${existing.counter}, incomingCounter: $counter)',
          );
          return SenderKeyRegistrationResult.retainedOrBackfilled;
        }

        // Backfill skipped message keys untuk [counter .. existing.counter - 1]
        // HANYA bila rantai HKDF dari chainKey masuk benar-benar menghasilkan
        // existing.chainKey pada existing.counter, dan dibatasi kuota maxSkippedKeys.
        // existing.counter TIDAK pernah dimundurkan (anti-replay tetap utuh).
        final gap = existing.counter - counter;
        if (gap <= 0 || gap > maxSkippedKeys) {
          _logger.w(
            'Melewati backfill SKDM untuk $senderId (keyId: $keyId): '
            'gap=$gap melebihi batas maxSkippedKeys=$maxSkippedKeys',
          );
          return SenderKeyRegistrationResult.rejectedInvalidChain;
        }
        final currentSkipped = await _store.getSkippedKeyCount(
          groupId,
          senderId,
          keyId,
        );
        if (currentSkipped + gap > maxSkippedKeys) {
          _logger.w(
            'Melewati backfill SKDM untuk $senderId (keyId: $keyId): '
            'total skipped (${currentSkipped + gap}) melebihi maxSkippedKeys=$maxSkippedKeys',
          );
          return SenderKeyRegistrationResult.rejectedInvalidChain;
        }

        var tempChainKey = List<int>.from(chainKey);
        final expiresAt = DateTime.now().toUtc().add(const Duration(days: 30));
        final pendingSkipped = <SkippedMessageKey>[];

        for (int c = counter; c < existing.counter; c++) {
          final msgSecretKey = await _hkdf.deriveKey(
            secretKey: SecretKey(tempChainKey),
            info: utf8.encode(infoMessageKey),
          );
          final msgKeyBytes = await msgSecretKey.extractBytes();
          pendingSkipped.add(
            SkippedMessageKey(
              groupId: groupId,
              senderId: senderId,
              keyId: keyId,
              counter: c,
              messageKey: msgKeyBytes,
              expiresAt: expiresAt,
            ),
          );

          final nextChainSecretKey = await _hkdf.deriveKey(
            secretKey: SecretKey(tempChainKey),
            info: utf8.encode(infoChainNext),
          );
          tempChainKey = await nextChainSecretKey.extractBytes();
        }

        if (!_bytesEqual(tempChainKey, existing.chainKey)) {
          _logger.w(
            'Menolak backfill SKDM untuk $senderId (keyId: $keyId): '
            'chainKey hasil derivasi tidak cocok dengan existing.chainKey pada counter ${existing.counter}',
          );
          return SenderKeyRegistrationResult.rejectedInvalidChain;
        }

        for (final skipped in pendingSkipped) {
          await _store.saveSkippedKey(skipped);
        }
        _logger.d(
          'Backfill ${pendingSkipped.length} skipped keys untuk $senderId '
          'di grup $groupId (keyId: $keyId, rentang: $counter..${existing.counter - 1})',
        );
        return SenderKeyRegistrationResult.retainedOrBackfilled;
      }

      final state = SenderKeyState(
        groupId: groupId,
        senderId: senderId,
        keyId: keyId,
        chainKey: chainKey,
        signingPublicKeyBytes: signingPublicKeyBytes,
        counter: counter,
        updatedAt: DateTime.now().toUtc(),
      );

      await _store.saveSenderState(state);
      await _store.pruneSenderStatesByRecency(
        groupId,
        senderId,
        maxStates: maxRetainedSenderStates,
        keepKeyId: keyId,
      );
      _logger.d(
        'Sender state disimpan untuk $senderId di grup $groupId (keyId: $keyId, counter: $counter)',
      );
      return SenderKeyRegistrationResult.installed;
    });
  }

  /// Mengganti sender state konflik untuk `(groupId, senderId, keyId)` secara atomik
  /// HANYA setelah sidik jari identitas Ed25519 kandidat terverifikasi persis.
  /// Seluruh `skipped_keys` milik state lama pada `keyId` sama ikut dihapus.
  Future<void> replaceSenderStateWithVerifiedCandidate({
    required String groupId,
    required String senderId,
    required int keyId,
    required List<int> chainKey,
    required List<int> signingPublicKeyBytes,
    int counter = 0,
  }) {
    if (keyId <= 0 || counter < 0) {
      throw const GroupE2eeException('keyId atau counter kandidat tidak valid');
    }
    if (chainKey.length != 32 || signingPublicKeyBytes.length != 32) {
      throw const GroupE2eeException(
        'Panjang chainKey atau signingPublicKey kandidat tidak valid',
      );
    }

    return _withChainLock('dec:$groupId:$senderId:$keyId', () async {
      await _store.deleteSkippedKeysForSenderKey(groupId, senderId, keyId);
      final state = SenderKeyState(
        groupId: groupId,
        senderId: senderId,
        keyId: keyId,
        chainKey: chainKey,
        signingPublicKeyBytes: signingPublicKeyBytes,
        counter: counter,
        updatedAt: DateTime.now().toUtc(),
      );
      await _store.saveSenderState(state);
      await _store.pruneSenderStatesByRecency(
        groupId,
        senderId,
        maxStates: maxRetainedSenderStates,
        keepKeyId: keyId,
      );
      _logger.i(
        'Sender state terverifikasi dipasang untuk $senderId '
        'di grup $groupId (keyId: $keyId, counter: $counter)',
      );
    });
  }

  /// Mengenkripsi teks pesan grup menggunakan Sender Key aktif kita.
  /// Parameter [fixedNonce] hanya diperbolehkan pada mode debug/pengujian deterministik.
  Future<GroupMessageEnvelope> encryptGroupMessage({
    required String groupId,
    String senderId = 'me',
    required String plaintext,
    @visibleForTesting Uint8List? fixedNonce,
  }) {
    if (fixedNonce != null && !kDebugMode) {
      throw StateError('fixedNonce hanya diizinkan pada mode pengujian.');
    }
    return _withChainLock('enc:$groupId', () async {
      final currentKey = await _getOrGenerateOurSenderKeyUnlocked(groupId);
      if (currentKey.ledgerCutoverRequired) {
        throw StateError(
          'Sender key grup $groupId memerlukan cutover ledger sebelum enkripsi.',
        );
      }

    // 1. Derivasi Message Key (32 bytes) dari Chain Key saat ini
    final msgSecretKey = await _hkdf.deriveKey(
      secretKey: SecretKey(currentKey.chainKey),
      info: utf8.encode(infoMessageKey),
    );
    final msgKeyBytes = await msgSecretKey.extractBytes();

    // 2. Ratchet Chain Key ke depan untuk pesan berikutnya
    final nextChainSecretKey = await _hkdf.deriveKey(
      secretKey: SecretKey(currentKey.chainKey),
      info: utf8.encode(infoChainNext),
    );
    final nextChainKeyBytes = await nextChainSecretKey.extractBytes();

    // 3. Buat Nonce 24-byte acak untuk XChaCha20-Poly1305 (atau fixedNonce untuk uji deterministik)
    final nonce = fixedNonce ?? Uint8List(24);
    if (fixedNonce == null) {
      for (int i = 0; i < 24; i++) {
        nonce[i] = _secureRandom.nextInt(256);
      }
    }
    final nonceB64 = base64Encode(nonce);

    // 4. Bangun AAD Kanonikal yang mengikat metadata envelope
    final aad = GroupMessageEnvelope.buildCanonicalAad(
      groupId: groupId,
      senderId: senderId,
      keyId: currentKey.keyId,
      counter: currentKey.counter,
      nonceB64: nonceB64,
    );

    // 5. Enkripsi plaintext dengan XChaCha20-Poly1305 + AAD
    final secretBox = await _cipher.encrypt(
      utf8.encode(plaintext),
      secretKey: SecretKey(msgKeyBytes),
      nonce: nonce,
      aad: utf8.encode(aad),
    );

    // Ciphertext menggabungkan cipher bytes + 16 bytes Poly1305 MAC
      final combinedCipher = Uint8List(
        secretBox.cipherText.length + secretBox.mac.bytes.length,
      );
      combinedCipher.setRange(
        0,
        secretBox.cipherText.length,
        secretBox.cipherText,
      );
    combinedCipher.setRange(
      secretBox.cipherText.length,
      combinedCipher.length,
      secretBox.mac.bytes,
    );
    final ciphertextB64 = base64Encode(combinedCipher);

    // 6. Tandatangani payload kanonikal `AAD:ciphertextB64` dengan Ed25519
    final signaturePayload = '$aad:$ciphertextB64';
    final signature = await _ed25519.sign(
      utf8.encode(signaturePayload),
      keyPair: currentKey.signingKeyPair,
    );
    final signatureB64 = base64Encode(signature.bytes);

    // 7. Simpan state ter-ratchet lewat CAS eksak (C1/C4: tidak boleh menimpa rotasi/ratchet konkuren).
    final updatedRecord = currentKey.copyWith(
      chainKey: nextChainKeyBytes,
      counter: currentKey.counter + 1,
      updatedAt: DateTime.now().toUtc(),
    );
    final saved = await _store.trySaveOurSenderKeyCas(
      expected: currentKey,
      next: updatedRecord,
      exactSnapshot: true,
    );
    if (!saved) {
      throw SenderKeyStaleEpochException(
        'Ratchet enkripsi grup $groupId ditolak karena record aktif berubah secara konkuren.',
      );
    }

    return GroupMessageEnvelope(
      version: 1,
      groupId: groupId,
      senderId: senderId,
      keyId: currentKey.keyId,
      counter: currentKey.counter,
      nonceB64: nonceB64,
      ciphertextB64: ciphertextB64,
      signatureB64: signatureB64,
    );
    });
  }

  /// Mendekripsi pesan grup menggunakan state sender key milik pengirim.
  Future<String> decryptGroupMessage({
    required String groupId,
    required String senderId,
    GroupMessageEnvelope? envelope,
    String? envelopeJson,
  }) async {
    final effectiveEnvelope =
        envelope ??
        (envelopeJson != null
            ? GroupMessageEnvelope.tryParse(envelopeJson)
            : null);
    if (effectiveEnvelope == null) {
      throw const GroupE2eeException(
        'Metadata envelope tidak valid atau payload corrupt',
      );
    }

    // 0. Validasi identitas envelope & batas dasar
    if (effectiveEnvelope.groupId != groupId ||
        effectiveEnvelope.senderId != senderId) {
      throw const GroupE2eeException(
        'Metadata envelope tidak cocok dengan grup atau pengirim',
      );
    }
    if (effectiveEnvelope.keyId <= 0 || effectiveEnvelope.counter < 0) {
      throw const GroupE2eeException(
        'Nilai keyId atau counter envelope tidak valid',
      );
    }

    return _withChainLock('dec:$groupId:$senderId:${effectiveEnvelope.keyId}', () async {
    // 1. Ambil state pengirim untuk (groupId, senderId, keyId)
      final state = await _store.getSenderState(
        groupId,
        senderId,
        effectiveEnvelope.keyId,
      );
    if (state == null) {
      throw GroupE2eeMissingSenderStateException(
        groupId: groupId,
        senderId: senderId,
        keyId: effectiveEnvelope.keyId,
          message:
              'Sender state belum terdaftar untuk pengirim $senderId (keyId: ${effectiveEnvelope.keyId})',
      );
    }

    // 2. Verifikasi tanda tangan digital Ed25519 SEBELUM menyentuh dekripsi
      final pubKey = SimplePublicKey(
        state.signingPublicKeyBytes,
        type: KeyPairType.ed25519,
      );
    final sigBytes = base64Decode(effectiveEnvelope.signatureB64);
    if (sigBytes.length != 64) {
        throw const GroupE2eeSignatureException(
          'Panjang tanda tangan Ed25519 tidak valid',
        );
    }

    final isValidSig = await _ed25519.verify(
      utf8.encode(effectiveEnvelope.signaturePayload),
      signature: Signature(sigBytes, publicKey: pubKey),
    );

    if (!isValidSig) {
      throw const GroupE2eeSignatureException(
        'Verifikasi tanda tangan digital Ed25519 gagal. Pesan telah dimodifikasi atau dipalsukan!',
      );
    }

    // 3. Resolusi Message Key berdasarkan counter pengirim.
    // State ratchet & skipped keys ditahan di memori sampai MAC AEAD tervalidasi (K-08).
    List<int> targetMessageKeyBytes;
    SenderKeyState? pendingUpdatedState;
    final pendingSkippedKeys = <SkippedMessageKey>[];

    if (effectiveEnvelope.counter == state.counter) {
      // Skenario A: Pesan tiba berurutan (in-order)
      final msgSecretKey = await _hkdf.deriveKey(
        secretKey: SecretKey(state.chainKey),
        info: utf8.encode(infoMessageKey),
      );
      targetMessageKeyBytes = await msgSecretKey.extractBytes();

      // Ratchet chain key ke depan
      final nextChainSecretKey = await _hkdf.deriveKey(
        secretKey: SecretKey(state.chainKey),
        info: utf8.encode(infoChainNext),
      );
      final nextChainKeyBytes = await nextChainSecretKey.extractBytes();

      // Tunda penyimpanan state pengirim hingga AEAD berhasil mendekripsi
      pendingUpdatedState = state.copyWith(
        chainKey: nextChainKeyBytes,
        counter: state.counter + 1,
        updatedAt: DateTime.now().toUtc(),
      );
    } else if (effectiveEnvelope.counter < state.counter) {
      // Skenario B: Pesan tiba terlambat (counter lebih kecil)
      // Ambil dan SEKETIKA HAPUS dari skipped message keys
      final skipped = await _store.takeSkippedKey(
        groupId,
        senderId,
        effectiveEnvelope.keyId,
        effectiveEnvelope.counter,
      );

      if (skipped == null) {
        throw const GroupE2eeReplayOrMissingKeyException(
          'Pesan tidak dapat didekripsi: Kunci telah dihapus atau pesan terdeteksi sebagai replay!',
        );
      }
      targetMessageKeyBytes = skipped.messageKey;
    } else {
      // Skenario C: Pesan tiba melompat ke depan (out-of-order)
      final skippedDelta = effectiveEnvelope.counter - state.counter;
      final currentSkippedTotal = await _store.getSkippedKeyCount(
        groupId,
        senderId,
        effectiveEnvelope.keyId,
      );

      if (currentSkippedTotal + skippedDelta > maxSkippedKeys) {
        throw GroupE2eeMaxSkippedKeysExceededException(
          'Lompatan counter ($skippedDelta) melebihi batas keras MAX_SKIPPED_KEYS ($maxSkippedKeys)',
        );
      }

      var tempChainKey = state.chainKey;
      final expiresAt = DateTime.now().toUtc().add(const Duration(days: 30));

      // Kumpulkan seluruh kunci yang terlewati dari state.counter sampai (effectiveEnvelope.counter - 1)
      for (int c = state.counter; c < effectiveEnvelope.counter; c++) {
        final skippedMsgKey = await _hkdf.deriveKey(
          secretKey: SecretKey(tempChainKey),
          info: utf8.encode(infoMessageKey),
        );
        final skippedMsgKeyBytes = await skippedMsgKey.extractBytes();

          pendingSkippedKeys.add(
            SkippedMessageKey(
          groupId: groupId,
          senderId: senderId,
          keyId: effectiveEnvelope.keyId,
          counter: c,
          messageKey: skippedMsgKeyBytes,
          expiresAt: expiresAt,
            ),
          );

        final nextChain = await _hkdf.deriveKey(
          secretKey: SecretKey(tempChainKey),
          info: utf8.encode(infoChainNext),
        );
        tempChainKey = await nextChain.extractBytes();
      }

      // Kunci untuk counter target
      final targetMsgKey = await _hkdf.deriveKey(
        secretKey: SecretKey(tempChainKey),
        info: utf8.encode(infoMessageKey),
      );
      targetMessageKeyBytes = await targetMsgKey.extractBytes();

      // Ratchet ke setelah target
      final finalChainKey = await _hkdf.deriveKey(
        secretKey: SecretKey(tempChainKey),
        info: utf8.encode(infoChainNext),
      );
      final finalChainKeyBytes = await finalChainKey.extractBytes();

      pendingUpdatedState = state.copyWith(
        chainKey: finalChainKeyBytes,
        counter: effectiveEnvelope.counter + 1,
        updatedAt: DateTime.now().toUtc(),
      );
    }

    // 4. Dekripsi Ciphertext menggunakan XChaCha20-Poly1305 + AAD
    try {
      final combinedCipher = base64Decode(effectiveEnvelope.ciphertextB64);
      if (combinedCipher.length < 16) {
          throw const GroupE2eeException(
            'Panjang ciphertext tidak valid (kurang dari MAC Poly1305)',
          );
      }

        final cipherText = combinedCipher.sublist(
          0,
          combinedCipher.length - 16,
        );
      final macBytes = combinedCipher.sublist(combinedCipher.length - 16);
      final nonceBytes = base64Decode(effectiveEnvelope.nonceB64);
      if (nonceBytes.length != 24) {
          throw const GroupE2eeException(
            'Panjang nonce XChaCha20 tidak valid (harus 24 byte)',
          );
      }

      final secretBox = SecretBox(
        cipherText,
        nonce: nonceBytes,
        mac: Mac(macBytes),
      );

      final decryptedBytes = await _cipher.decrypt(
        secretBox,
        secretKey: SecretKey(targetMessageKeyBytes),
        aad: utf8.encode(effectiveEnvelope.canonicalAad),
      );

      for (final skipped in pendingSkippedKeys) {
        await _store.saveSkippedKey(skipped);
      }
      if (pendingUpdatedState != null) {
        await _store.saveSenderState(pendingUpdatedState);
      }

      return utf8.decode(decryptedBytes, allowMalformed: true);
    } catch (e) {
      // C22/R8: error storage sesudah AEAD berhasil (simpan skipped/state)
      // adalah transient bertipe, bukan kegagalan dekripsi permanen.
      if (e is SenderKeyStorageException) rethrow;
      if (e is TimeoutException) rethrow;
      if (e is GroupE2eeException) rethrow;
      throw GroupE2eeException('Gagal mendekripsi ciphertext: $e', e);
    }
    });
  }
}
