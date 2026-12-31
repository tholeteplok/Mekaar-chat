import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:logger/logger.dart';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../../core/constants/strings.dart';
import '../../core/storage/mekaar_secure_storage.dart';

import 'supabase_service.dart';
import '../../features/auth/services/new_device_clean_slate_service.dart';
import 'group_e2ee_service.dart';
import 'package:crypto/crypto.dart' as crypto;
import '../../features/auth/providers/password_change_alert_listener.dart';

/// Hasil terstruktur dekripsi pesan 1:1 v1 (sementara vs permanen).
class E2eeDirectDecryptOutcome {
  final String content;
  final bool isUndecryptable;
  final bool isPermanentFailure;

  const E2eeDirectDecryptOutcome({
    required this.content,
    this.isUndecryptable = false,
    this.isPermanentFailure = false,
  });
}

class _CachedRoomKey {
  final SecretKey key;
  final String peerId;
  final String peerPublicKeyFingerprint;

  const _CachedRoomKey({
    required this.key,
    required this.peerId,
    required this.peerPublicKeyFingerprint,
  });
}

/// Dilempar saat proses enkripsi gagal karena masalah *sementara*
/// (jaringan, error server, dsb) — BUKAN karena lawan bicara memang belum
/// punya kunci publik. Pemanggil (mis. ChatRepository.sendMessage) HARUS
/// memperlakukan ini sebagai kegagalan pengiriman (fail-closed), bukan
/// alasan untuk mengirim plaintext diam-diam.
class E2eeUnavailableException implements Exception {
  final String message;
  final Object? cause;
  E2eeUnavailableException(this.message, [this.cause]);

  @override
  String toString() => 'E2eeUnavailableException: $message'
      '${cause != null ? ' (cause: $cause)' : ''}';
}

/// Layanan E2EE untuk chat 1:1 (teks, lokasi, dan media).
///
/// Skema:
/// - Identitas akun: keypair X25519. Private key disimpan per-akun di
///   flutter_secure_storage; public key dipublikasi ke profiles.e2ee_public_key.
/// - Kunci room: ECDH(priv saya, pub lawan) -> HKDF-SHA256
///   (info 'mekaar-room:{roomId}') -> kunci XChaCha20-Poly1305.
///   Kedua pihak menurunkan kunci yang sama (model TOFU).
/// - Envelope pesan di kolom content (is_encrypted = true):
///   {"v":1,"a":"xchacha20poly1305","ct":base64(nonce||cipher||mac)}.
/// - Media: kunci file acak per lampiran; ciphertext yang di-upload; kunci file
///   dikirim di dalam envelope pesan (ikut terenkripsi E2EE).
/// - Identitas bersifat device-only: private key tidak pernah di-backup ke
///   server. Perangkat baru membuat identitas baru secara penuh.
class E2eeService {
  E2eeService._();

  static final E2eeService instance = E2eeService._();
  static final Logger _logger = Logger();

  static const String _privStorageKeyPrefix = 'e2ee_identity_private_v1_';
  static const String algorithmName = 'xchacha20poly1305';

  /// Memeriksa secara constant-time apakah seluruh byte [bytes] bernilai nol
  /// (mis. shared secret X25519 dari titik small-order Curve25519).
  @visibleForTesting
  static bool isAllZeroSharedSecret(List<int> bytes) {
    if (bytes.isEmpty) return true;
    var acc = 0;
    for (final b in bytes) {
      acc |= b;
    }
    return acc == 0;
  }

  /// Sentinel internal bila dekripsi gagal (mis. kunci belum ada di perangkat ini / MAC mismatch).
  /// Pesan dengan isi ini akan disaring keluar dari UI sehingga tidak mengotori riwayat obrolan.
  static const String undecryptableSentinel = '[mekaar_undecryptable_payload]';

  /// Untuk kompatibilitas backward bagi pemanggil lama yang merujuk [undecryptableText].
  static const String undecryptableText = undecryptableSentinel;

  /// Memeriksa apakah teks pesan merupakan penanda gagal dekripsi.
  static bool isUndecryptable(String? text) {
    if (text == null || text.isEmpty) return false;
    return text == undecryptableSentinel ||
        text == MekaarCopy.hiddenPreviewFallback;
  }

  final SupabaseService _supabase = SupabaseService();
  final FlutterSecureStorage _secureStorage = MekaarSecureStorage.instance;
  final X25519 _x25519 = X25519();
  final Xchacha20 _cipher = Xchacha20.poly1305Aead();

  Completer<void>? _ensureIdentityCompleter;
  SimpleKeyPair? _identity;
  String? _identityPublicB64;
  final Map<String, _CachedRoomKey> _roomKeys = {};
  final Map<String, Completer<SecretKey?>> _roomKeyInflight = {};
  final Map<String, DateTime> _lastForceRefreshAt = {};
  final Map<String, int> _roomKeyGeneration = {};
  static const Duration _rekeyCooldown = Duration(seconds: 30);

  @visibleForTesting
  Future<String?> Function(String roomId, String myUserId)?
      resolvePeerIdOverrideForTest;

  @visibleForTesting
  Future<({bool found, String? publicKeyB64})> Function(String peerId)?
      fetchPeerPublicKeyOverrideForTest;

  @visibleForTesting
  SimpleKeyPair? identityOverrideForTest;

  @visibleForTesting
  String? currentUserIdOverrideForTest;

  @visibleForTesting
  String? debugCachedPeerFingerprint(String roomId) =>
      _roomKeys[roomId]?.peerPublicKeyFingerprint;

  @visibleForTesting
  void resetCacheForTest() {
    _roomKeys.clear();
    _roomKeyInflight.clear();
    _lastForceRefreshAt.clear();
    _roomKeyGeneration.clear();
    resolvePeerIdOverrideForTest = null;
    fetchPeerPublicKeyOverrideForTest = null;
    identityOverrideForTest = null;
    currentUserIdOverrideForTest = null;
  }

  /// True jika kunci yang saat ini aktif adalah kunci baru (freshly generated).
  bool _isFreshKey = false;
  bool get isFreshKey => _isFreshKey;

  String? get myPublicKeyB64 => _identityPublicB64;

  String _storageKeyFor(String userId) => '$_privStorageKeyPrefix$userId';

  // ── Identitas ──────────────────────────────────────────────

  /// Memeriksa apakah identitas E2EE lokal sudah tersedia di perangkat ini untuk [userId].
  Future<bool> hasLocalIdentity({String? userId}) async {
    final uid = userId ?? _supabase.currentUserId;
    if (uid == null || uid.isEmpty) return false;
    try {
      final raw = await _secureStorage.read(key: _storageKeyFor(uid));
      return raw != null && raw.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Memastikan identitas E2EE lokal tersedia untuk perangkat ini (device-only).
  /// Jika kunci lokal belum ada, buat identitas baru untuk perangkat ini dan
  /// tandai `_isFreshKey = true` agar alur perangkat baru dapat memandu penandaan ulang vault.
  ///
  /// Bila [allowDuringPendingCleanSlate] `false` (default untuk pemanggil latar)
  /// dan clean slate perangkat baru sedang tertunda/armed, pembuatan identitas
  /// baru dilewati agar tidak mendahului penandaan `history_cleared_at`.
  Future<void> ensureIdentity({bool allowDuringPendingCleanSlate = false}) async {
    if (_identity != null) return;
    // Lock: jika inisialisasi sedang berjalan, tunggu hingga selesai
    if (_ensureIdentityCompleter != null) {
      return _ensureIdentityCompleter!.future;
    }
    _ensureIdentityCompleter = Completer<void>();
    try {
      final userId = _supabase.currentUserId;
      if (userId == null) {
        _ensureIdentityCompleter!.complete();
        return;
      }

      // 1. Coba muat dari secure storage lokal
      try {
        final raw = await _secureStorage.read(key: _storageKeyFor(userId));
        if (raw != null) {
          final bytes = base64Decode(raw);
          await _loadIdentityFromBytes(bytes);
          _isFreshKey = false;
          await _publishPublicKeyIfNeeded();
          _ensureIdentityCompleter!.complete();
          return;
        }
      } catch (e) {
        _logger.e('Gagal memuat identitas dari secure storage', error: e);
      }

      // 2. Gerbang balapan clean slate: jangan buat identitas baru dari jalur latar.
      if (!allowDuringPendingCleanSlate &&
          await NewDeviceCleanSlateService.instance
              .shouldSkipBackgroundIdentityInit(userId)) {
        _logger.i(
          'Melewati pembuatan identitas E2EE latar: clean slate perangkat baru tertunda.',
        );
        _ensureIdentityCompleter!.complete();
        return;
      }

      // 3. Identitas lokal tidak ada (perangkat baru / instal ulang):
      //    Backup identitas bersifat device-only -> buat identitas baru untuk perangkat ini.
      _logger.i('Identitas lokal tidak ditemukan; membuat identitas E2EE device-only baru.');
      await _generateAndPublishIdentity(userId);
      _isFreshKey = true;
      _ensureIdentityCompleter!.complete();
    } catch (e) {
      _ensureIdentityCompleter?.completeError(e);
      rethrow;
    } finally {
      _ensureIdentityCompleter = null;
    }
  }

  Future<void> _loadIdentityFromBytes(List<int> privateBytes) async {
    _identity = await _x25519.newKeyPairFromSeed(privateBytes);
    final pub = await _identity!.extractPublicKey();
    _identityPublicB64 = base64Encode(pub.bytes);
  }

  Future<void> _generateAndPublishIdentity(
    String userId, {
    bool rethrowOnFailure = false,
  }) async {
    try {
      _logger.w('Generating new E2EE identity for user $userId');
      _identity = await _x25519.newKeyPair();
      final privBytes = await _identity!.extractPrivateKeyBytes();
      await _secureStorage.write(
        key: _storageKeyFor(userId),
        value: base64Encode(privBytes),
      );
      _logger.i('Successfully generated and saved new E2EE identity');
      final pub = await _identity!.extractPublicKey();
      _identityPublicB64 = base64Encode(pub.bytes);
      _isFreshKey = true;
      await _publishPublicKeyIfNeeded(
        force: true,
        rethrowOnFailure: rethrowOnFailure,
      );
    } catch (e) {
      _logger.e('Gagal generate dan mempublikasikan identitas', error: e);
      if (rethrowOnFailure) rethrow;
    }
  }

  String _generateE2eeResetEventMarker() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    String hex(int start, int end) => bytes
        .sublist(start, end)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final uuid =
        '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
    return 'E2EE_IDENTITY_RESET:$uuid';
  }

  // ── Reset Identitas ─────────────────────────────────────────

  /// Reset identitas E2EE secara sadar (user memilih ini karena lupa PIN).
  /// Urutan fail-closed (T-E1-5, T-4):
  /// 1. Daftarkan & tulis penanda `E2EE_IDENTITY_RESET:<uuid>` sekaligus kosongkan
  ///    `e2ee_key_backup = null` ke server, lalu verifikasi hasil update
  ///    `.select('id, last_security_event, e2ee_key_backup').maybeSingle()`.
  ///    Bila 0 baris / gagal / salah satu nilai tidak cocok, batalkan total
  ///    TANPA menyentuh kunci lokal maupun backup.
  /// 2. Hanya sesudah kedua kondisi server terverifikasi, hapus kunci lokal
  ///    lama, reset identitas grup, dan terbitkan pasangan kunci baru.
  Future<void> forceResetIdentity({
    @visibleForTesting String? userIdForTest,
    @visibleForTesting
    Future<Map<String, dynamic>?> Function(
      String userId,
      Map<String, dynamic> patch,
    )?
        profilePatchForTest,
    @visibleForTesting Future<void> Function(String userId)? deleteLocalKeyForTest,
    @visibleForTesting
    Future<void> Function(String userId)? resetGroupIdentityForTest,
    @visibleForTesting Future<void> Function(String userId)? publishIdentityForTest,
  }) async {
    final userId = userIdForTest ?? _supabase.currentUserId;
    if (userId == null || userId.isEmpty) return;

    _logger.w('⚠️ Force reset E2EE identity for user $userId — '
        'pesan lama tidak akan bisa dibaca lagi.');

    final eventMarker = _generateE2eeResetEventMarker();
    await PasswordChangeAlertListener.recordLocalSecurityEventPersisted(
      userId,
      eventMarker,
    );

    final patchFn = profilePatchForTest ??
        (String uid, Map<String, dynamic> patch) async {
          return await _supabase.client
              .from('profiles')
              .update(patch)
              .eq('id', uid)
              .select('id, last_security_event, e2ee_key_backup')
              .maybeSingle();
        };

    // 1. Verifikasi KEDUA mutasi server (penanda reset DAN pengosongan backup)
    //    SEBELUM destruksi kunci lokal apa pun dijalankan.
    final serverRow = await patchFn(userId, {
      'last_security_event': eventMarker,
      'e2ee_key_backup': null,
    });
    if (serverRow == null ||
        serverRow['last_security_event'] != eventMarker ||
        !serverRow.containsKey('e2ee_key_backup') ||
        serverRow['e2ee_key_backup'] != null) {
      throw StateError(
        'Penulisan penanda reset keamanan atau pengosongan backup mengembalikan 0 baris atau tidak cocok. Reset identitas dibatalkan agar kunci dan backup lama tetap utuh.',
      );
    }

    // 2. Hapus kunci lokal lama (jika ada) hanya setelah penanda + pengosongan backup terverifikasi di server
    if (deleteLocalKeyForTest != null) {
      await deleteLocalKeyForTest(userId);
    } else {
      try {
        await _secureStorage.delete(key: _storageKeyFor(userId));
      } catch (_) {}
    }

    // Bersihkan state
    _identity = null;
    _identityPublicB64 = null;
    invalidateAllRoomKeys();

    // Reset kunci Ed25519 identitas grup sebelum mempublikasikan kunci publik baru
    if (resetGroupIdentityForTest != null) {
      await resetGroupIdentityForTest(userId);
    } else {
      await GroupE2eeService.instance.resetIdentity(userId: userId);
    }

    // Generate & publikasikan kunci baru (propagate kegagalan)
    if (publishIdentityForTest != null) {
      await publishIdentityForTest(userId);
    } else {
      await _generateAndPublishIdentity(userId, rethrowOnFailure: true);
    }
  }

  Future<void> _publishPublicKeyIfNeeded({
    bool force = false,
    bool rethrowOnFailure = false,
  }) async {
    final userId = _supabase.currentUserId;
    final pubB64 = _identityPublicB64;
    if (userId == null || pubB64 == null) return;

    String? ed25519PubB64;
    try {
      final ed25519PubBytes =
          await GroupE2eeService.instance.getIdentityPublicKey(userId: userId);
      ed25519PubB64 = base64Encode(ed25519PubBytes);
    } catch (e) {
      _logger.w('Gagal mengekstrak ed25519 identity key: $e');
    }

    if (!force) {
      try {
        final row = await _supabase.client
            .from('profiles')
            .select('e2ee_public_key, ed25519_identity_key')
            .eq('id', userId)
            .maybeSingle();
        if (row != null) {
          final serverPub = row['e2ee_public_key'] as String?;
          final serverEd = row['ed25519_identity_key'] as String?;
          // Jangan timpa balik kunci publik X25519 baru di server apabila perangkat ini
          // hanya memuat kunci lama lokal (!isFreshKey) dan server sudah berubah.
          // Namun jika ed25519_identity_key di server masih kosong, tetap terbitkan.
          if (!_isFreshKey &&
              serverPub != null &&
              serverPub.isNotEmpty &&
              serverPub != pubB64) {
            if (ed25519PubB64 != null &&
                (serverEd == null || serverEd.isEmpty)) {
              try {
                await _supabase.client
                    .from('profiles')
                    .update({'ed25519_identity_key': ed25519PubB64})
                    .eq('id', userId);
              } catch (_) {}
            }
            _logger.w(
              'Kunci publik server berbeda dari kunci lama lokal; tidak menimpa e2ee_public_key server.',
            );
            return;
          }
          if (serverPub == pubB64 &&
              (ed25519PubB64 == null || serverEd == ed25519PubB64)) {
            return;
          }
        }
      } catch (e) {
        _logger.w('Gagal memeriksa kunci publik yang ada', error: e);
        return;
      }
    }

    try {
      await _supabase.client.from('profiles').update({
        'e2ee_public_key': pubB64,
        'e2ee_key_updated_at': DateTime.now().toIso8601String(),
      }).eq('id', userId);
    } catch (e) {
      _logger.e('Gagal memperbarui kunci publik X25519 di profil', error: e);
      if (rethrowOnFailure) rethrow;
    }

    // Pisahkan pembaruan ed25519_identity_key agar kegagalan pada satu kolom
    // (mis. belum adanya grant kolom di server lama) tidak menggagalkan publikasi
    // kunci publik X25519.
    if (ed25519PubB64 != null) {
      try {
        await _supabase.client
            .from('profiles')
            .update({'ed25519_identity_key': ed25519PubB64})
            .eq('id', userId);
      } catch (e) {
        _logger.w(
          'Gagal memperbarui ed25519_identity_key di profil secara terpisah',
          error: e,
        );
      }
    }
  }

  /// Invalidate cache kunci room tertentu (mis. saat sync kunci dipicu manual,
  /// verifikasi/perubahan kunci lawan, atau re-keying otomatis).
  /// Turut menghapus cooldown force-refresh dan menaikkan generasi agar
  /// derivasi konkuren lama tidak menimpa state baru.
  void invalidateRoomKey(String roomId) {
    _roomKeys.remove(roomId);
    _lastForceRefreshAt.remove(roomId);
    _roomKeyInflight.remove(roomId);
    _roomKeyGeneration[roomId] = (_roomKeyGeneration[roomId] ?? 0) + 1;
  }

  /// Invalidate seluruh cache kunci room yang terikat ke [peerUserId].
  void invalidateRoomKeysForPeer(String peerUserId) {
    if (peerUserId.isEmpty) return;
    final roomIds = _roomKeys.entries
        .where((e) => e.value.peerId == peerUserId)
        .map((e) => e.key)
        .toList();
    for (final rid in roomIds) {
      invalidateRoomKey(rid);
    }
  }

  /// Invalidate semua cache kunci room.
  void invalidateAllRoomKeys() {
    final allIds = <String>{
      ..._roomKeys.keys,
      ..._lastForceRefreshAt.keys,
      ..._roomKeyInflight.keys,
    };
    _roomKeys.clear();
    _lastForceRefreshAt.clear();
    _roomKeyInflight.clear();
    for (final rid in allIds) {
      _roomKeyGeneration[rid] = (_roomKeyGeneration[rid] ?? 0) + 1;
    }
  }

  /// Bersihkan cache sesi saat logout (identitas per-akun tetap di storage).
  void clearSession() {
    _identity = null;
    _identityPublicB64 = null;
    invalidateAllRoomKeys();
  }

  /// Hapus permanen kunci privat identitas X25519 milik [userId] dari
  /// secure storage serta bersihkan cache sesi (dipakai saat hapus akun, HA-08).
  Future<void> deleteLocalKeyForUser(String userId) async {
    if (userId.isEmpty) {
      clearSession();
      return;
    }
    try {
      await _secureStorage
          .delete(key: _storageKeyFor(userId))
          .timeout(const Duration(seconds: 2));
    } finally {
      clearSession();
    }
  }

  // ── Kunci room (ECDH + HKDF) ───────────────────────────────

  /// Ambil/derive kunci room. Melempar [E2eeUnavailableException] bila
  /// terjadi kegagalan *sementara* (jaringan/server) — pemanggil TIDAK boleh
  /// menganggap ini sama dengan "lawan belum punya kunci" dan diam-diam
  /// mengirim plaintext. Hanya return null bila status "belum ada kunci
  /// publik lawan" itu sendiri sudah dipastikan (bukan karena gagal query).
  Future<({String? peerId, bool found, String? peerPubB64, SimpleKeyPair identity})>
      _fetchFreshPeerKeyMaterial(String roomId) async {
    final overrideUserId = currentUserIdOverrideForTest;
    final overrideIdentity = identityOverrideForTest;
    if (overrideUserId == null || overrideIdentity == null) {
      if (await NewDeviceCleanSlateService.instance
          .shouldSkipBackgroundIdentityInit(_supabase.currentUserId)) {
        throw E2eeUnavailableException(
          'Menunggu penyiapan perangkat baru selesai',
        );
      }
      await ensureIdentity();
    }
    final userId = overrideUserId ?? _supabase.currentUserId;
    final identity = overrideIdentity ?? _identity;
    if (userId == null || identity == null) {
      throw E2eeUnavailableException('Identitas E2EE lokal belum siap');
    }

    String peerId = userId;
    try {
      if (resolvePeerIdOverrideForTest != null) {
        final resolved = await resolvePeerIdOverrideForTest!(roomId, userId);
        if (resolved != null && resolved.isNotEmpty) peerId = resolved;
      } else {
        final peer = await _supabase.client
            .from('room_participants')
            .select('profile_id')
            .eq('room_id', roomId)
            .neq('profile_id', userId)
            .maybeSingle();
        if (peer != null) peerId = peer['profile_id'] as String;
      }
    } catch (e) {
      throw E2eeUnavailableException(
        'Gagal memuat data partisipan room',
        e,
      );
    }

    String? peerPubB64;
    bool peerRowFound = false;
    try {
      if (fetchPeerPublicKeyOverrideForTest != null) {
        final res = await fetchPeerPublicKeyOverrideForTest!(peerId);
        peerRowFound = res.found;
        peerPubB64 = res.publicKeyB64;
      } else {
        final row = await _supabase.client
            .from('public_profiles')
            .select('e2ee_public_key')
            .eq('id', peerId)
            .maybeSingle();
        peerRowFound = row != null;
        peerPubB64 = row?['e2ee_public_key'] as String?;
      }
    } catch (e) {
      throw E2eeUnavailableException(
        'Gagal memuat kunci publik lawan bicara',
        e,
      );
    }

    return (
      peerId: peerId,
      found: peerRowFound,
      peerPubB64: peerPubB64,
      identity: identity,
    );
  }

  Future<SecretKey> _deriveAndCacheRoomKey({
    required String roomId,
    required String peerId,
    required String peerPubB64,
    required SimpleKeyPair identity,
    required int startGen,
  }) async {
    try {
      final shared = await _x25519.sharedSecretKey(
        keyPair: identity,
        remotePublicKey: SimplePublicKey(
          base64Decode(peerPubB64),
          type: KeyPairType.x25519,
        ),
      );
      final sharedBytes = await shared.extractBytes();
      if (isAllZeroSharedSecret(sharedBytes)) {
        throw E2eeUnavailableException(
          'Kunci publik lawan tidak valid (shared secret nol).',
        );
      }

      final hkdf = Hkdf(hmac: Hmac(Sha256()), outputLength: 32);
      final roomKey = await hkdf.deriveKey(
        secretKey: shared,
        info: utf8.encode('mekaar-room:$roomId'),
      );
      final fp = getPublicKeyFingerprint(peerPubB64);
      if ((_roomKeyGeneration[roomId] ?? 0) == startGen) {
        _roomKeys[roomId] = _CachedRoomKey(
          key: roomKey,
          peerId: peerId,
          peerPublicKeyFingerprint: fp,
        );
      }
      return roomKey;
    } catch (e) {
      if (e is E2eeUnavailableException) rethrow;
      throw E2eeUnavailableException('Gagal menurunkan kunci room', e);
    }
  }

  Future<SecretKey?> _roomKey(
    String roomId, {
    bool forceRefresh = false,
    bool verifyPeerFingerprint = false,
  }) async {
    final now = DateTime.now();

    // Jalur kirim: verifikasi fingerprint kunci publik lawan segar sebelum enkripsi.
    // Gagal mengambil kunci segar bersifat fail-closed (lempar E2eeUnavailableException).
    if (verifyPeerFingerprint) {
      final startGen = _roomKeyGeneration[roomId] ?? 0;
      final material = await _fetchFreshPeerKeyMaterial(roomId);
      final peerId = material.peerId;
      final peerPubB64 = material.peerPubB64;
      if (!material.found ||
          peerId == null ||
          peerPubB64 == null ||
          peerPubB64.isEmpty) {
        if ((_roomKeyGeneration[roomId] ?? 0) == startGen) {
          _roomKeys.remove(roomId);
        }
        return null;
      }
      final freshFp = getPublicKeyFingerprint(peerPubB64);
      final cached = _roomKeys[roomId];
      if (cached != null &&
          cached.peerId == peerId &&
          cached.peerPublicKeyFingerprint == freshFp &&
          (_roomKeyGeneration[roomId] ?? 0) == startGen) {
        return cached.key;
      }
      return _deriveAndCacheRoomKey(
        roomId: roomId,
        peerId: peerId,
        peerPubB64: peerPubB64,
        identity: material.identity,
        startGen: startGen,
      );
    }

    if (forceRefresh) {
      final lastRefresh = _lastForceRefreshAt[roomId];
      if (lastRefresh != null && now.difference(lastRefresh) < _rekeyCooldown) {
        final cached = _roomKeys[roomId];
        if (cached != null) return cached.key;
      }
    } else {
      final cached = _roomKeys[roomId];
      if (cached != null) return cached.key;
    }

    // Single-Flight: Jika ada query _roomKey untuk roomId ini yang sedang berlangsung,
    // gabungkan dan tunggu future yang sama (mencegah 50+ request paralel).
    if (_roomKeyInflight.containsKey(roomId)) {
      return _roomKeyInflight[roomId]!.future;
    }

    final startGen = _roomKeyGeneration[roomId] ?? 0;
    final completer = Completer<SecretKey?>();
    completer.future.ignore();
    _roomKeyInflight[roomId] = completer;

    try {
      if (forceRefresh) {
        _roomKeys.remove(roomId);
        _lastForceRefreshAt[roomId] = now;
      }

      final material = await _fetchFreshPeerKeyMaterial(roomId);
      final peerId = material.peerId;
      final peerPubB64 = material.peerPubB64;
      if (!material.found ||
          peerId == null ||
          peerPubB64 == null ||
          peerPubB64.isEmpty) {
        completer.complete(null);
        return null;
      }

      final roomKey = await _deriveAndCacheRoomKey(
        roomId: roomId,
        peerId: peerId,
        peerPubB64: peerPubB64,
        identity: material.identity,
        startGen: startGen,
      );
      completer.complete(roomKey);
      return roomKey;
    } catch (e, st) {
      completer.completeError(e, st);
      rethrow;
    } finally {
      if (identical(_roomKeyInflight[roomId], completer)) {
        _roomKeyInflight.remove(roomId);
      }
    }
  }

  // ── Envelope pesan ─────────────────────────────────────────

  /// Enkripsi plaintext untuk room.
  /// - Memverifikasi fingerprint kunci publik lawan segar sebelum enkripsi;
  ///   bila berbeda dari cache, kunci room diturunkan ulang dari kunci segar.
  /// - Return null HANYA bila lawan room dipastikan belum punya kunci
  ///   publik (akun lama) — pemanggil boleh mengirim plaintext sebagai
  ///   fallback yang disengaja.
  /// - Melempar [E2eeUnavailableException] bila enkripsi atau fetch kunci
  ///   gagal (fail-closed, tidak pernah pakai kunci lama atau plaintext).
  Future<String?> encryptForRoom(String roomId, String plainText) async {
    final key = await _roomKey(roomId, verifyPeerFingerprint: true);
    if (key == null) return null;
    try {
      final box = await _cipher.encrypt(
        utf8.encode(plainText),
        secretKey: key,
      );
      return jsonEncode({
        'v': 1,
        'a': algorithmName,
        'ct': base64Encode(box.concatenation()),
      });
    } catch (e) {
      throw E2eeUnavailableException('Gagal mengenkripsi pesan', e);
    }
  }

  /// Dekripsi envelope 1:1 v1 beserta klasifikasi kegagalan (sementara vs permanen).
  Future<E2eeDirectDecryptOutcome> decryptForRoomDetailed(
    String roomId,
    String content,
  ) async {
    Map<dynamic, dynamic> map;
    try {
      final decoded = jsonDecode(content);
      if (decoded is! Map) {
        return E2eeDirectDecryptOutcome(content: content);
      }
      map = decoded;
    } catch (_) {
      return E2eeDirectDecryptOutcome(content: content);
    }

    if (map['a'] != algorithmName || map['ct'] is! String) {
      return E2eeDirectDecryptOutcome(content: content);
    }

    final hadCachedKey = _roomKeys.containsKey(roomId);

    // Pass 1: Coba dekripsi dengan kunci saat ini/cached
    try {
      final key = await _roomKey(roomId);
      if (key == null) {
        _logger.e('decryptForRoom failed: key is null for room $roomId');
        return const E2eeDirectDecryptOutcome(
          content: undecryptableText,
          isUndecryptable: true,
          isPermanentFailure: false,
        );
      }
      final ctString = map['ct'] as String;
      final ctBytes = base64Decode(ctString);

      final box = SecretBox.fromConcatenation(
        ctBytes,
        nonceLength: 24,
        macLength: 16,
      );
      final clear = await _cipher.decrypt(box, secretKey: key);
      return E2eeDirectDecryptOutcome(
        content: utf8.decode(clear, allowMalformed: true),
      );
    } catch (e, st) {
      final isCryptoOrFormatError =
          e is SecretBoxAuthenticationError ||
          e is FormatException ||
          e is ArgumentError;
      // Jika Pass 1 gagal karena MAC/format dan kunci berasal dari cache,
      // lakukan Pass 2: Auto-rekeying dengan mengambil public key terbaru dari server.
      if (hadCachedKey && isCryptoOrFormatError) {
        try {
          _logger.w(
            'Pass 1 decrypt gagal di room $roomId. Mencoba Auto-Rekeying (Pass 2)...',
          );
          final freshKey = await _roomKey(roomId, forceRefresh: true);
          if (freshKey != null) {
            final ctString = map['ct'] as String;
            final ctBytes = base64Decode(ctString);

            final box = SecretBox.fromConcatenation(
              ctBytes,
              nonceLength: 24,
              macLength: 16,
            );
            final clear = await _cipher.decrypt(box, secretKey: freshKey);
            _logger.i('Auto-Rekeying Pass 2 berhasil untuk room $roomId!');
            return E2eeDirectDecryptOutcome(
              content: utf8.decode(clear, allowMalformed: true),
            );
          }
          return const E2eeDirectDecryptOutcome(
            content: undecryptableText,
            isUndecryptable: true,
            isPermanentFailure: false,
          );
        } catch (e2) {
          final isPass2Permanent =
              e2 is SecretBoxAuthenticationError ||
              e2 is FormatException ||
              e2 is ArgumentError;
          if (e2 is SecretBoxAuthenticationError) {
            _logger.w(
              'Pesan lama tidak cocok dengan kunci baru di room $roomId (MAC mismatch).',
            );
          } else {
            _logger.w('Pass 2 Auto-Rekeying gagal di room $roomId: $e2');
          }
          return E2eeDirectDecryptOutcome(
            content: undecryptableText,
            isUndecryptable: true,
            isPermanentFailure: isPass2Permanent,
          );
        }
      }

      if (e is SecretBoxAuthenticationError) {
        _logger.w(
          'Pesan lama tidak cocok dengan kunci saat ini di room $roomId (MAC mismatch).',
        );
      } else if (e is E2eeUnavailableException) {
        _logger.w('decryptForRoom ditunda di room $roomId: ${e.message}');
      } else {
        _logger.e(
          'decryptForRoom error in room $roomId',
          error: e,
          stackTrace: st,
        );
      }
      return E2eeDirectDecryptOutcome(
        content: undecryptableText,
        isUndecryptable: true,
        isPermanentFailure: isCryptoOrFormatError,
      );
    }
  }

  /// Dekripsi envelope; passthrough bila konten bukan envelope;
  /// placeholder bila kunci tidak tersedia / MAC gagal.
  Future<String> decryptForRoom(String roomId, String content) async =>
      (await decryptForRoomDetailed(roomId, content)).content;

  // ── Media (kunci file acak per lampiran) ───────────────────
  static const List<int> _paddedMediaMagic = [0x4D, 0x4B, 0x50, 0x31]; // 'MKP1'

  Future<({Uint8List bytes, String keyB64})> encryptMedia(
    List<int> bytes,
  ) async {
    final plainBytes = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    return Isolate.run(() => _encryptMediaInIsolate(plainBytes));
  }

  static Future<({Uint8List bytes, String keyB64})> _encryptMediaInIsolate(
    Uint8List bytes,
  ) async {
    final cipher = Xchacha20.poly1305Aead();
    final fileKey = await cipher.newSecretKey();

    // Padding pertahanan analisis trafik (Traffic Analysis Resistance):
    // Format: Magic 'MKP1' (4 bytes) + Original Length uint32 big-endian (4 bytes) + Plaintext + Random Padding.
    // Dibulatkan ke kelipatan 16 KB (16384 bytes) dengan batas minimum 16 KB.
    final origLen = bytes.length;
    final headerAndDataLen = 8 + origLen;
    const blockSize = 16384;
    final targetLen = ((headerAndDataLen + blockSize - 1) ~/ blockSize) * blockSize;
    final paddingLen = targetLen - headerAndDataLen;

    final paddedBuffer = Uint8List(targetLen);
    paddedBuffer.setRange(0, 4, _paddedMediaMagic);
    paddedBuffer[4] = (origLen >> 24) & 0xFF;
    paddedBuffer[5] = (origLen >> 16) & 0xFF;
    paddedBuffer[6] = (origLen >> 8) & 0xFF;
    paddedBuffer[7] = origLen & 0xFF;
    paddedBuffer.setRange(8, 8 + origLen, bytes);

    if (paddingLen > 0) {
      final random = Random.secure();
      for (int i = 8 + origLen; i < targetLen; i++) {
        paddedBuffer[i] = random.nextInt(256);
      }
    }

    final box = await cipher.encrypt(paddedBuffer, secretKey: fileKey);
    final keyBytes = await fileKey.extractBytes();
    final resultBytes = box.concatenation();
    return (bytes: resultBytes, keyB64: base64Encode(keyBytes));
  }

  Future<List<int>> decryptMedia(List<int> bytes, String keyB64) async {
    final cipherBytes = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    return Isolate.run(() => _decryptMediaInIsolate(cipherBytes, keyB64));
  }

  static Future<Uint8List> _decryptMediaInIsolate(
    Uint8List bytes,
    String keyB64,
  ) async {
    final cipher = Xchacha20.poly1305Aead();
    final box = SecretBox.fromConcatenation(
      bytes,
      nonceLength: 24,
      macLength: 16,
    );
    final decrypted =
        await cipher.decrypt(box, secretKey: SecretKey(base64Decode(keyB64)));
    final decryptedBytes =
        decrypted is Uint8List ? decrypted : Uint8List.fromList(decrypted);

    // Cek apakah berkas memiliki header padding 'MKP1'
    if (decryptedBytes.length >= 8 &&
        decryptedBytes[0] == _paddedMediaMagic[0] &&
        decryptedBytes[1] == _paddedMediaMagic[1] &&
        decryptedBytes[2] == _paddedMediaMagic[2] &&
        decryptedBytes[3] == _paddedMediaMagic[3]) {
      final origLen = (decryptedBytes[4] << 24) |
          (decryptedBytes[5] << 16) |
          (decryptedBytes[6] << 8) |
          decryptedBytes[7];
      if (origLen >= 0 && 8 + origLen <= decryptedBytes.length) {
        return Uint8List.sublistView(decryptedBytes, 8, 8 + origLen);
      }
    }

    // Kompatibilitas mundur: berkas lama tanpa padding
    return decryptedBytes;
  }

  /// Reset identitas E2EE secara sadar tanpa menghapus paksa baris `messages`
  /// dari klien (server RLS menjaga integritas pesan; sesi lain diberi tahu
  /// via penanda `E2EE_IDENTITY_RESET:`).
  /// Dipanggil saat user melakukan Reset PIN / Lupa PIN terverifikasi.
  Future<void> forceResetAndPurgeOldMessages() async {
    await forceResetIdentity();
  }

  /// Generate sidik jari (Safety Number) dari kunci publik E2EE.
  /// Mengambil hash SHA-256 dari kunci publik lalu memformatnya dalam kelompok 4-karakter hex.
  static String getPublicKeyFingerprint(String publicKeyB64) {
    if (publicKeyB64.isEmpty) return '';
    try {
      final bytes = base64Decode(publicKeyB64);
      final hash = crypto.sha256.convert(bytes).bytes;
      final hexString = hash.map((b) => b.toRadixString(16).padLeft(2, '0')).join().toUpperCase();
      
      final chunks = <String>[];
      for (var i = 0; i < hexString.length; i += 4) {
        final end = (i + 4 < hexString.length) ? i + 4 : hexString.length;
        chunks.add(hexString.substring(i, end));
      }
      return chunks.join(' ');
    } catch (_) {
      return '';
    }
  }

  Future<String?> getPeerPublicKey(String otherUserId) async {
    final keys = await getPeerPublicKeys(otherUserId);
    return keys.x25519PublicKey;
  }

  /// Mengambil kunci publik X25519 (1:1) dan kunci identitas Ed25519 (grup) lawan bicara.
  Future<({String? x25519PublicKey, String? ed25519IdentityKey})>
      getPeerPublicKeys(String otherUserId) async {
    try {
      final row = await _supabase.client
          .from('public_profiles')
          .select('e2ee_public_key, ed25519_identity_key')
          .eq('id', otherUserId)
          .maybeSingle();
      return (
        x25519PublicKey: row?['e2ee_public_key'] as String?,
        ed25519IdentityKey: row?['ed25519_identity_key'] as String?,
      );
    } catch (_) {
      return (x25519PublicKey: null, ed25519IdentityKey: null);
    }
  }
}
