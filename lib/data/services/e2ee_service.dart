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
import 'group_e2ee_service.dart';
import 'package:crypto/crypto.dart' as crypto;
import '../../features/auth/providers/password_change_alert_listener.dart';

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
/// - Backup: private key di-wrap dengan kunci Argon2id(PIN) v3 (dengan dukungan
///   migrasi backup PBKDF2 legacy) dan disimpan di profiles.e2ee_key_backup
///   agar riwayat dapat dipulihkan di perangkat baru.
class E2eeService {
  E2eeService._();

  static final E2eeService instance = E2eeService._();
  static final Logger _logger = Logger();

  static const String _privStorageKeyPrefix = 'e2ee_identity_private_v1_';
  static const int _pbkdf2Iterations = 100000;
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
        text == '[mekaar_undecryptable_payload]' ||
        text == MekaarCopy.hiddenPreviewFallback;
  }

  final SupabaseService _supabase = SupabaseService();
  final FlutterSecureStorage _secureStorage = MekaarSecureStorage.instance;
  final X25519 _x25519 = X25519();
  final Xchacha20 _cipher = Xchacha20.poly1305Aead();

  Completer<void>? _ensureIdentityCompleter;
  SimpleKeyPair? _identity;
  String? _identityPublicB64;
  final Map<String, SecretKey> _roomKeys = {};
  final Map<String, Completer<SecretKey?>> _roomKeyInflight = {};
  final Map<String, DateTime> _lastForceRefreshAt = {};
  static const Duration _rekeyCooldown = Duration(seconds: 30);

  /// True jika perangkat ini belum punya kunci lokal tapi ada backup di server.
  /// UI harus meminta PIN untuk memulihkan sebelum membiarkan user masuk chat.
  bool _needsRestore = false;
  bool get needsRestore => _needsRestore;

  /// True jika kunci yang saat ini aktif adalah kunci baru (freshly generated),
  /// bukan kunci yang dipulihkan dari backup. Digunakan untuk mencegah
  /// overwrite backup lama secara tidak sengaja.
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
  Future<void> ensureIdentity() async {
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
          _needsRestore = false;
          _isFreshKey = false;
          await _publishPublicKeyIfNeeded();
          _ensureIdentityCompleter!.complete();
          return;
        }
      } catch (e) {
        _logger.e('Gagal memuat identitas dari secure storage', error: e);
      }

      // 2. Identitas lokal tidak ada (perangkat baru / instal ulang):
      //    Backup identitas bersifat device-only -> buat identitas baru untuk perangkat ini.
      _logger.i('Identitas lokal tidak ditemukan; membuat identitas E2EE device-only baru.');
      await _generateAndPublishIdentity(userId);
      _needsRestore = false;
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
      _needsRestore = false;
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

  // ── Backup & Restore API ────────────────────────────────────

  /// Cek apakah user sudah punya backup E2EE di server (profiles.e2ee_key_backup).
  Future<bool> hasBackupOnServer() async {
    try {
      final userId = _supabase.currentUserId;
      if (userId == null) return false;
      final row = await _supabase.client
          .from('profiles')
          .select('e2ee_key_backup')
          .eq('id', userId)
          .maybeSingle();
      final backup = row?['e2ee_key_backup'] as String?;
      return backup != null && backup.isNotEmpty;
    } catch (e) {
      _logger.e('Gagal memeriksa backup E2EE di server', error: e);
      return false;
    }
  }

  /// Coba pulihkan identitas dari backup di server menggunakan [pin].
  /// Mengembalikan true jika berhasil, false jika gagal (PIN salah / tidak ada backup).
  /// TIDAK melempar exception — aman digunakan di UI.
  Future<bool> tryRestoreWithPin(String pin) async {
    try {
      final result = await restoreWithPin(pin);
      if (result) {
        _needsRestore = false;
        _isFreshKey = false;
      }
      return result;
    } catch (e) {
      _logger.e('tryRestoreWithPin gagal', error: e);
      return false;
    }
  }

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
    _roomKeys.clear();
    _needsRestore = false;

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
          await GroupE2eeService.instance.getIdentityPublicKey();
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
          // Jangan timpa balik kunci publik baru di server apabila perangkat ini
          // hanya memuat kunci lama lokal (!isFreshKey) dan server sudah berubah.
          if (!_isFreshKey &&
              serverPub != null &&
              serverPub.isNotEmpty &&
              serverPub != pubB64) {
            _logger.w(
              'Kunci publik server berbeda dari kunci lama lokal; tidak menimpa server.',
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
      final updateData = <String, dynamic>{
        'e2ee_public_key': pubB64,
        'e2ee_key_updated_at': DateTime.now().toIso8601String(),
      };
      if (ed25519PubB64 != null) {
        updateData['ed25519_identity_key'] = ed25519PubB64;
      }

      await _supabase.client
          .from('profiles')
          .update(updateData)
          .eq('id', userId);
    } catch (e) {
      _logger.e('Gagal memperbarui kunci publik di profil', error: e);
      if (rethrowOnFailure) rethrow;
    }
  }

  /// Invalidate cache kunci room tertentu (mis. saat sync kunci dipicu manual
  /// atau saat re-keying otomatis).
  void invalidateRoomKey(String roomId) {
    _roomKeys.remove(roomId);
  }

  /// Invalidate semua cache kunci room.
  void invalidateAllRoomKeys() {
    _roomKeys.clear();
  }

  /// Bersihkan cache sesi saat logout (identitas per-akun tetap di storage).
  void clearSession() {
    _identity = null;
    _identityPublicB64 = null;
    _roomKeys.clear();
    _lastForceRefreshAt.clear();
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
  Future<SecretKey?> _roomKey(String roomId, {bool forceRefresh = false}) async {
    final now = DateTime.now();

    if (forceRefresh) {
      final lastRefresh = _lastForceRefreshAt[roomId];
      if (lastRefresh != null && now.difference(lastRefresh) < _rekeyCooldown) {
        final cached = _roomKeys[roomId];
        if (cached != null) return cached;
      }
    } else {
      final cached = _roomKeys[roomId];
      if (cached != null) return cached;
    }

    // Single-Flight: Jika ada query _roomKey untuk roomId ini yang sedang berlangsung,
    // gabungkan dan tunggu future yang sama (mencegah 50+ request paralel).
    if (_roomKeyInflight.containsKey(roomId)) {
      return _roomKeyInflight[roomId]!.future;
    }

    final completer = Completer<SecretKey?>();
    // Abaikan unhandled async error di event loop jika terjadi error saat belum ada listener konkuren
    completer.future.ignore();
    _roomKeyInflight[roomId] = completer;

    try {
      if (forceRefresh) {
        _roomKeys.remove(roomId);
        _lastForceRefreshAt[roomId] = now;
      }

      await ensureIdentity();
      final userId = _supabase.currentUserId;
      final identity = _identity;
      if (userId == null || identity == null) {
        // Belum login / identitas lokal belum siap — ini kondisi sementara
        // juga (identitas semestinya selalu ada untuk pengguna yang login),
        // jadi diperlakukan sebagai kegagalan, bukan fallback plaintext.
        throw E2eeUnavailableException('Identitas E2EE lokal belum siap');
      }

      // Room self_device tidak punya lawan — pakai kunci publik sendiri.
      String peerId = userId;
      try {
        final peer = await _supabase.client
            .from('room_participants')
            .select('profile_id')
            .eq('room_id', roomId)
            .neq('profile_id', userId)
            .maybeSingle();
        if (peer != null) peerId = peer['profile_id'] as String;
      } catch (e) {
        throw E2eeUnavailableException(
          'Gagal memuat data partisipan room',
          e,
        );
      }

      String? peerPubB64;
      bool peerRowFound = false;
      try {
        final row = await _supabase.client
            .from('public_profiles')
            .select('e2ee_public_key')
            .eq('id', peerId)
            .maybeSingle();
        peerRowFound = row != null;
        peerPubB64 = row?['e2ee_public_key'] as String?;
      } catch (e) {
        throw E2eeUnavailableException(
          'Gagal memuat kunci publik lawan bicara',
          e,
        );
      }

      if (!peerRowFound) {
        // Query berhasil tapi baris lawan memang tidak ada (akun dihapus dsb).
        // Ini status pasti, bukan kegagalan sementara — aman untuk fallback.
        completer.complete(null);
        return null;
      }
      if (peerPubB64 == null || peerPubB64.isEmpty) {
        // Query berhasil, lawan memang belum pernah mempublikasikan kunci
        // (akun lama sebelum fitur E2EE ada). Fallback plaintext sah di sini.
        completer.complete(null);
        return null;
      }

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
        _roomKeys[roomId] = roomKey;
        completer.complete(roomKey);
        return roomKey;
      } catch (e) {
        if (e is E2eeUnavailableException) rethrow;
        // Kunci publik lawan ada tapi proses kriptografi gagal (format
        // korup dsb) — ini kegagalan nyata, bukan "tidak ada kunci".
        throw E2eeUnavailableException('Gagal menurunkan kunci room', e);
      }
    } catch (e, st) {
      completer.completeError(e, st);
      rethrow;
    } finally {
      _roomKeyInflight.remove(roomId);
    }
  }

  // ── Envelope pesan ─────────────────────────────────────────

  /// Enkripsi plaintext untuk room.
  /// - Return null HANYA bila lawan room dipastikan belum punya kunci
  ///   publik (akun lama) — pemanggil boleh mengirim plaintext sebagai
  ///   fallback yang disengaja.
  /// - Melempar [E2eeUnavailableException] bila enkripsi gagal karena
  ///   sebab sementara (jaringan/server/kripto). Pemanggil WAJIB
  ///   memperlakukan ini sebagai kegagalan kirim (fail-closed), BUKAN
  ///   mengirim plaintext diam-diam.
  Future<String?> encryptForRoom(String roomId, String plainText) async {
    final key = await _roomKey(roomId);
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

  /// Dekripsi envelope; passthrough bila konten bukan envelope;
  /// placeholder bila kunci tidak tersedia / MAC gagal.
  /// Mendukung 2-Pass Decryption & Auto-Rekeying bila lawan baru mengganti kunci publik.
  Future<String> decryptForRoom(String roomId, String content) async {
    Map<dynamic, dynamic> map;
    try {
      final decoded = jsonDecode(content);
      if (decoded is! Map) return content;
      map = decoded;
    } catch (_) {
      return content;
    }

    if (map['a'] != algorithmName || map['ct'] is! String) return content;

    final hadCachedKey = _roomKeys.containsKey(roomId);

    // Pass 1: Coba dekripsi dengan kunci saat ini/cached
    try {
      final key = await _roomKey(roomId);
      if (key == null) {
        _logger.e('decryptForRoom failed: key is null for room $roomId');
        return undecryptableText;
      }
      final ctString = map['ct'] as String;
      final ctBytes = base64Decode(ctString);

      final box = SecretBox.fromConcatenation(
        ctBytes,
        nonceLength: 24,
        macLength: 16,
      );
      final clear = await _cipher.decrypt(box, secretKey: key);
      return utf8.decode(clear, allowMalformed: true);
    } catch (e, st) {
      // Jika Pass 1 gagal dan kunci sebelumnya berasal dari cache,
      // lakukan Pass 2: Auto-rekeying dengan mengambil public key terbaru dari server.
      if (hadCachedKey) {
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
            return utf8.decode(clear, allowMalformed: true);
          }
        } catch (e2) {
          if (e2 is SecretBoxAuthenticationError) {
            _logger.w(
              'Pesan lama tidak cocok dengan kunci baru di room $roomId (MAC mismatch).',
            );
          } else {
            _logger.w('Pass 2 Auto-Rekeying gagal di room $roomId: $e2');
          }
        }
      } else {
        if (e is SecretBoxAuthenticationError) {
          _logger.w(
            'Pesan lama tidak cocok dengan kunci saat ini di room $roomId (MAC mismatch).',
          );
        } else if (e is E2eeUnavailableException) {
          // Identitas lokal belum siap (misal menunggu pemulihan dengan PIN).
          // Log ringkas tanpa spamming full stack trace error.
          _logger.w('decryptForRoom ditunda di room $roomId: ${e.message}');
        } else {
          _logger.e(
            'decryptForRoom error in room $roomId',
            error: e,
            stackTrace: st,
          );
        }
      }
      return undecryptableText;
    }
  }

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

  // ── Backup & restore via PIN ───────────────────────────────

  /// Wrap private key dengan kunci Argon2id(PIN) lalu simpan ke profil.
  /// Dipanggil saat PIN dibuat/diubah. Best-effort.
  Future<void> backupWithPin(String pin) async {
    try {
      await ensureIdentity();
      final userId = _supabase.currentUserId;
      final identity = _identity;
      if (userId == null || identity == null) return;

      final privBytes = await identity.extractPrivateKeyBytes();
      List<int>? edSeed;
      try {
        edSeed = await GroupE2eeService.instance.exportIdentitySeed(userId: userId);
      } catch (_) {}

      final secretPayload = edSeed != null
          ? utf8.encode(jsonEncode({
              'x25519': base64Encode(privBytes),
              'ed25519': base64Encode(edSeed),
            }))
          : privBytes;

      final salt = _randomBytes(16);
      final wrapKey = await _pinKeyArgon2id(pin, salt);
      final box = await _cipher.encrypt(secretPayload, secretKey: wrapKey);

      await _supabase.client
          .from('profiles')
          .update({
            'e2ee_key_backup': jsonEncode({
              'v': 3,
              'kdf': 'argon2id-v3',
              'salt': base64Encode(salt),
              'ct': base64Encode(box.concatenation()),
            }),
          })
          .eq('id', userId);
    } catch (e) {
      _logger.e('Gagal melakukan backup identitas E2EE dengan PIN', error: e);
    }
  }

  /// Varian ketat [backupWithPin]: melempar bila pengguna/identitas lokal tidak ada,
  /// bila ekspor seed Ed25519 gagal, bila update gagal, atau bila verifikasi baca-ulang
  /// + dekripsi `ct` dengan kunci turunan [pin] gagal.
  Future<void> backupWithPinStrict(String pin) async {
    final userId = _supabase.currentUserId;
    if (userId == null || userId.isEmpty) {
      throw StateError('Pengguna belum masuk untuk backup E2EE.');
    }
    if (!await hasLocalIdentity(userId: userId)) {
      throw StateError('Identitas E2EE lokal belum tersedia di perangkat.');
    }
    await ensureIdentity();
    final identity = _identity;
    if (identity == null) {
      throw StateError('Identitas E2EE gagal dimuat ke memori.');
    }

    final privBytes = await identity.extractPrivateKeyBytes();
    final edSeed =
        await GroupE2eeService.instance.exportIdentitySeed(userId: userId);
    if (edSeed.isEmpty) {
      throw StateError('Seed identitas grup Ed25519 tidak tersedia.');
    }

    final secretPayload = utf8.encode(jsonEncode({
      'x25519': base64Encode(privBytes),
      'ed25519': base64Encode(edSeed),
    }));

    final salt = _randomBytes(16);
    final wrapKey = await _pinKeyArgon2id(pin, salt);
    final box = await _cipher.encrypt(secretPayload, secretKey: wrapKey);
    final encodedBlob = jsonEncode({
      'v': 3,
      'kdf': 'argon2id-v3',
      'salt': base64Encode(salt),
      'ct': base64Encode(box.concatenation()),
    });

    await _supabase.client
        .from('profiles')
        .update({'e2ee_key_backup': encodedBlob})
        .eq('id', userId);

    final verifyBlob = await fetchBackupBlobStrict();
    if (verifyBlob == null || verifyBlob.isEmpty) {
      throw StateError('Verifikasi baca ulang backup E2EE kosong.');
    }
    final parsed = jsonDecode(verifyBlob);
    if (parsed is! Map<String, dynamic>) {
      throw StateError('Format JSON backup E2EE tidak valid.');
    }
    final verifySalt = base64Decode(parsed['salt'] as String);
    final verifyCt = base64Decode(parsed['ct'] as String);
    final verifyWrapKey = await _pinKeyArgon2id(pin, verifySalt);
    final verifyBox = SecretBox.fromConcatenation(
      verifyCt,
      nonceLength: 24,
      macLength: 16,
    );
    await _cipher.decrypt(verifyBox, secretKey: verifyWrapKey);
  }

  /// Mengambil blob `e2ee_key_backup` baris profil aktif secara ketat.
  Future<String?> fetchBackupBlobStrict() async {
    final userId = _supabase.currentUserId;
    if (userId == null || userId.isEmpty) {
      throw StateError('Pengguna belum masuk untuk membaca backup E2EE.');
    }
    final row = await _supabase.client
        .from('profiles')
        .select('e2ee_key_backup')
        .eq('id', userId)
        .maybeSingle();
    if (row == null) {
      throw StateError('Baris profil pengguna tidak ditemukan.');
    }
    return row['e2ee_key_backup'] as String?;
  }

  /// Memulihkan blob `e2ee_key_backup` (termasuk `null`) dan membuktikan baca-ulang.
  Future<void> restoreBackupBlobStrict(String? blob) async {
    final userId = _supabase.currentUserId;
    if (userId == null || userId.isEmpty) {
      throw StateError('Pengguna belum masuk untuk memulihkan backup E2EE.');
    }
    await _supabase.client
        .from('profiles')
        .update({'e2ee_key_backup': blob})
        .eq('id', userId);
    final readBack = await fetchBackupBlobStrict();
    if (readBack != blob) {
      throw StateError('Verifikasi pemulihan blob backup E2EE gagal.');
    }
  }

  /// Pulihkan identitas dari backup bila perangkat ini belum punya kunci.
  /// Return true bila identitas lokal sudah/berhasil tersedia.
  Future<bool> restoreWithPin(String pin) async {
    try {
      final userId = _supabase.currentUserId;
      if (userId == null) return false;

      final hasLocal = await _secureStorage.read(key: _storageKeyFor(userId));
      if (hasLocal != null) return true;

      final row = await _supabase.client
          .from('profiles')
          .select('e2ee_key_backup, e2ee_public_key')
          .eq('id', userId)
          .maybeSingle();
      final backup = row?['e2ee_key_backup'] as String?;
      final expectedPub = row?['e2ee_public_key'] as String?;
      if (backup == null || backup.isEmpty) return false;

      final map = jsonDecode(backup) as Map;
      final salt = base64Decode(map['salt'] as String);
      final kdfType = map['kdf'] as String? ?? 'pbkdf2-sha256-100000';
      final version = (map['v'] as num?)?.toInt() ?? 1;

      final SecretKey wrapKey;
      if (kdfType == 'argon2id-v3' || version >= 3) {
        wrapKey = await _pinKeyArgon2id(pin, salt);
      } else if (kdfType == 'argon2id') {
        wrapKey = await _pinKeyArgon2id(pin, salt, legacy: true);
      } else {
        wrapKey = await _pinKeyPBKDF2(pin, salt);
      }

      final box = SecretBox.fromConcatenation(
        base64Decode(map['ct'] as String),
        nonceLength: 24,
        macLength: 16,
      );
      final decryptedBytes = await _cipher.decrypt(box, secretKey: wrapKey);

      List<int> privBytes = decryptedBytes;
      List<int>? edSeed;
      try {
        final maybeJson = jsonDecode(utf8.decode(decryptedBytes));
        if (maybeJson is Map && maybeJson['x25519'] is String) {
          privBytes = base64Decode(maybeJson['x25519'] as String);
          if (maybeJson['ed25519'] is String) {
            edSeed = base64Decode(maybeJson['ed25519'] as String);
          }
        }
      } catch (_) {
        // Legacy format: raw 32-byte X25519 seed
      }

      await _loadIdentityFromBytes(privBytes);
      if (edSeed != null && edSeed.length == 32) {
        await GroupE2eeService.instance.importIdentitySeed(edSeed, userId: userId);
      }

      // Auto-upgrade backup KDF to Argon2id-v3 in background if it was legacy
      if (kdfType != 'argon2id-v3' || version < 3) {
        backupWithPin(pin);
      }

      // Self-healing: Pastikan kunci publik X25519 dan Ed25519 di server selalu sinkron dengan perangkat aktif.
      final needsForcePublish = expectedPub != null &&
          expectedPub.isNotEmpty &&
          expectedPub != _identityPublicB64;
      if (needsForcePublish) {
        _logger.w('Self-healing: Kunci publik di server ($expectedPub) '
            'berbeda dengan kunci hasil restore ($_identityPublicB64). '
            'Memperbarui kunci publik di server agar cocok dengan backup.');
      }
      await _publishPublicKeyIfNeeded(force: needsForcePublish);

      await _secureStorage.write(
        key: _storageKeyFor(userId),
        value: base64Encode(privBytes),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Reset identitas E2EE secara sadar tanpa menghapus paksa baris `messages`
  /// dari klien (server RLS menjaga integritas pesan; sesi lain diberi tahu
  /// via penanda `E2EE_IDENTITY_RESET:`).
  /// Dipanggil saat user melakukan Reset PIN / Lupa PIN terverifikasi.
  Future<void> forceResetAndPurgeOldMessages() async {
    await forceResetIdentity();
  }

  Future<SecretKey> _pinKeyPBKDF2(String pin, List<int> salt) async {
    const iterations = _pbkdf2Iterations;
    final keyBytes = await Isolate.run(
      () => _derivePinPbkdf2BytesInIsolate(pin, salt, iterations),
    );
    return SecretKey(keyBytes);
  }

  static Future<List<int>> _derivePinPbkdf2BytesInIsolate(
    String pin,
    List<int> salt,
    int iterations,
  ) async {
    final pbkdf2 = Pbkdf2(
      macAlgorithm: Hmac(Sha256()),
      iterations: iterations,
      bits: 256,
    );
    final key = await pbkdf2.deriveKey(
      secretKey: SecretKey(utf8.encode(pin)),
      nonce: salt,
    );
    return key.extractBytes();
  }

  Future<SecretKey> _pinKeyArgon2id(
    String pin,
    List<int> salt, {
    bool legacy = false,
  }) async {
    final memory = legacy ? 12000 : 19456;
    final keyBytes = await Isolate.run(
      () => _derivePinArgon2idBytesInIsolate(pin, salt, memory),
    );
    return SecretKey(keyBytes);
  }

  static Future<List<int>> _derivePinArgon2idBytesInIsolate(
    String pin,
    List<int> salt,
    int memory,
  ) async {
    final argon2 = Argon2id(
      memory: memory,
      iterations: 2,
      parallelism: 1,
      hashLength: 32,
    );
    final key = await argon2.deriveKey(
      secretKey: SecretKey(utf8.encode(pin)),
      nonce: salt,
    );
    return key.extractBytes();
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

  List<int> _randomBytes(int length) {
    final random = Random.secure();
    return List<int>.generate(length, (_) => random.nextInt(256));
  }
}
