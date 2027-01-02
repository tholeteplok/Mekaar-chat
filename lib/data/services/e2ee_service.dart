import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:logger/logger.dart';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../../core/constants/strings.dart';
import '../../core/storage/mekaar_secure_storage.dart';

import 'e2ee_key_trust_service.dart';
import 'supabase_service.dart';
import '../../features/auth/services/new_device_clean_slate_service.dart';
import 'group_e2ee_service.dart';
import 'package:crypto/crypto.dart' as crypto;
import '../../features/auth/providers/password_change_alert_listener.dart';

export 'e2ee_storage_state.dart';

/// Kode sebab terstruktur untuk kegagalan dekripsi 1:1 (tanpa isi pesan atau PII).
enum DirectDecryptFailureReason {
  none('none'),
  v1FreshKeyMacMismatch('v1_fresh_key_mac_mismatch'),
  v1OrphanedServerPublicKeyDetected('v1_orphaned_server_pubkey_detected'),
  v1IdentityConflictBlocked('v1_identity_conflict_blocked'),
  v1PublishPendingBlocked('v1_publish_pending_blocked'),
  v1IdentityUnconfirmed('v1_identity_unconfirmed'),
  v2NormalOrOldEpoch('v2_normal_or_old_epoch'),
  v2IdentityMismatch('v2_identity_mismatch'),
  transient('transient');

  final String code;
  const DirectDecryptFailureReason(this.code);
}

/// Catatan diagnostik lokal ringkas tanpa isi pesan, ciphertext, roomId, maupun ID pengguna.
class DirectDecryptDiagnosticEntry {
  final String protocol;
  final DirectDecryptFailureReason reason;
  final bool isPermanent;
  final DateTime recordedAtUtc;

  const DirectDecryptDiagnosticEntry({
    required this.protocol,
    required this.reason,
    required this.isPermanent,
    required this.recordedAtUtc,
  });

  Map<String, Object> toSafeMap() => {
        'protocol': protocol,
        'reason': reason.code,
        'permanent': isPermanent,
        'ts': recordedAtUtc.toUtc().toIso8601String(),
      };
}

/// Ring buffer diagnostik dekripsi lokal bebas PII (maks 50 entri di memori).
class DirectDecryptDiagnosticsLog {
  DirectDecryptDiagnosticsLog._();

  static final Logger _diagLogger = Logger();
  static const int _maxEntries = 50;
  static final List<DirectDecryptDiagnosticEntry> _entries = [];

  static List<DirectDecryptDiagnosticEntry> get entries =>
      List<DirectDecryptDiagnosticEntry>.unmodifiable(_entries);

  static void record({
    required String protocol,
    required DirectDecryptFailureReason reason,
    required bool isPermanent,
  }) {
    if (reason == DirectDecryptFailureReason.none) return;
    final entry = DirectDecryptDiagnosticEntry(
      protocol: protocol == 'v2' ? 'v2' : 'v1',
      reason: reason,
      isPermanent: isPermanent,
      recordedAtUtc: DateTime.now().toUtc(),
    );
    _entries.add(entry);
    if (_entries.length > _maxEntries) {
      _entries.removeAt(0);
    }
    _diagLogger.w(
      '[DirectDecryptDiag] protocol=${entry.protocol} '
      'reason=${entry.reason.code} permanent=${entry.isPermanent}',
    );
  }

  @visibleForTesting
  static void clearForTest() {
    _entries.clear();
  }
}

/// Status sinkronisasi kunci publik lokal perangkat ini terhadap server.
enum OwnIdentitySyncStatus {
  uninitialized,
  synced,
  publishPending,
  unconfirmed,
  serverMissing,
  conflictWithServer,
  storageError,
}

/// Hasil perbandingan sidik jari perangkat lokal (diturunkan dari private key lokal)
/// terhadap sidik jari kunci publik saya yang tersimpan di server.
class OwnIdentityFingerprintStatus {
  final OwnIdentitySyncStatus status;
  final String localFingerprint;
  final String? serverFingerprint;
  final String? errorMessage;

  const OwnIdentityFingerprintStatus({
    required this.status,
    this.localFingerprint = '',
    this.serverFingerprint,
    this.errorMessage,
  });

  bool get isConflict => status == OwnIdentitySyncStatus.conflictWithServer;
  bool get isSynced => status == OwnIdentitySyncStatus.synced;
  bool get isPublishPending => status == OwnIdentitySyncStatus.publishPending;
  bool get isUnconfirmed => status == OwnIdentitySyncStatus.unconfirmed;
  bool get isServerMissing => status == OwnIdentitySyncStatus.serverMissing;
  bool get isStorageError => status == OwnIdentitySyncStatus.storageError;
}

/// Hasil terstruktur dekripsi pesan 1:1 v1 (sementara vs permanen + kode sebab).
class E2eeDirectDecryptOutcome {
  final String content;
  final bool isUndecryptable;
  final bool isPermanentFailure;
  final DirectDecryptFailureReason reason;

  const E2eeDirectDecryptOutcome({
    required this.content,
    this.isUndecryptable = false,
    this.isPermanentFailure = false,
    this.reason = DirectDecryptFailureReason.none,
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

class _RoomKeyLookupResult {
  final SecretKey? key;
  final String? peerId;
  final String? peerFingerprint;
  final bool fetchedFreshFromServer;

  const _RoomKeyLookupResult({
    required this.key,
    this.peerId,
    this.peerFingerprint,
    required this.fetchedFreshFromServer,
  });
}

class _InFlightRoomKey {
  final int roomGen;
  final int globalGen;
  String? peerId;
  int? peerGen;
  final bool isFreshFetch;
  final bool isVerifyCaller;
  final Completer<_RoomKeyLookupResult?> completer;

  _InFlightRoomKey({
    required this.roomGen,
    required this.globalGen,
    required this.isFreshFetch,
    required this.isVerifyCaller,
    required this.completer,
  });
}

/// Dilempar saat kunci perangkat lokal masih berstatus `publishPending`
/// (belum terverifikasi terbit di server). Pesan ditahan tanpa enkripsi
/// memakai identitas yang belum dikenal lawan.
class E2eePublishPendingException extends E2eeUnavailableException {
  E2eePublishPendingException([
    super.message =
        'Kunci perangkat sedang disinkronkan ke server. Pesan ditahan agar tetap dapat dibaca penerima.',
  ]);

  @override
  String toString() => 'E2eePublishPendingException: $message';
}

/// Dilempar saat status kunci perangkat lokal terhadap server belum dapat
/// dikonfirmasi (mis. jaringan gagal atau `serverMissing`).
class E2eeIdentityUnconfirmedException extends E2eeUnavailableException {
  E2eeIdentityUnconfirmedException([
    super.message =
        'Status kunci perangkat belum terkonfirmasi dengan server. Periksa koneksi lalu coba lagi.',
  ]);

  @override
  String toString() => 'E2eeIdentityUnconfirmedException: $message';
}

/// Dilempar saat kunci publik perangkat lama lokal berbeda dari kunci publik
/// aktif di server (tanpa state `publishPending`). Pengiriman & penerimaan
/// dihentikan secara terang sampai pengguna memilih tindakan sadar.
class E2eeIdentityConflictException extends E2eeUnavailableException {
  final String localFingerprint;
  final String serverFingerprint;

  E2eeIdentityConflictException({
    required this.localFingerprint,
    required this.serverFingerprint,
    String message =
        'Kunci perangkat ini berbeda dari kunci aktif di server. Pilih tindakan untuk melanjutkan.',
  }) : super(message);

  @override
  String toString() => 'E2eeIdentityConflictException: $message';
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
  static const String _publishPendingKeyPrefix = 'e2ee_pub_pending_v1_';
  static const String _ed25519PublishPendingKeyPrefix =
      'e2ee_ed25519_pub_pending_v1_';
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
  final Map<String, _InFlightRoomKey> _roomKeyInflight = {};
  final Map<String, DateTime> _lastForceRefreshAt = {};
  final Map<String, int> _roomKeyGeneration = {};
  final Map<String, int> _peerKeyGeneration = {};
  final Map<String, Set<String>> _knownRoomsByPeer = {};
  int _globalKeyGeneration = 0;
  bool _needsPostResumeIdentityCheck = false;
  int _requiredReconcileEpoch = 0;
  int _inFlightReconcileEpoch = 0;
  Future<OwnIdentityFingerprintStatus>? _inFlightReconcile;
  static const Duration _rekeyCooldown = Duration(seconds: 30);

  /// Status reaktif sinkronisasi/konflik identitas v1 lokal vs server.
  final ValueNotifier<OwnIdentityFingerprintStatus> identityStatusNotifier =
      ValueNotifier(
        const OwnIdentityFingerprintStatus(
          status: OwnIdentitySyncStatus.uninitialized,
        ),
      );

  @visibleForTesting
  Future<String?> Function(String roomId, String myUserId)?
      resolvePeerIdOverrideForTest;

  @visibleForTesting
  Future<List<String>> Function(String roomId, String myUserId)?
      listActiveRoomParticipantIdsOverrideForTest;

  @visibleForTesting
  Future<String?> Function(String roomId)? roomTypeOverrideForTest;

  @visibleForTesting
  Future<({bool found, String? publicKeyB64})> Function(String peerId)?
      fetchPeerPublicKeyOverrideForTest;

  @visibleForTesting
  Future<({String? x25519PublicKey, String? ed25519IdentityKey})> Function(
    String peerId,
  )?
      getPeerPublicKeysOverrideForTest;

  @visibleForTesting
  FlutterSecureStorage? secureStorageOverrideForTest;

  @visibleForTesting
  Future<Map<String, dynamic>?> Function(String userId)?
      fetchOwnProfileRowOverrideForTest;

  @visibleForTesting
  Future<Map<String, dynamic>?> Function(
    String userId,
    Map<String, dynamic> patch,
  )?
      updateOwnProfileRowOverrideForTest;

  @visibleForTesting
  Future<String?> Function()? getEd25519PublicKeyB64OverrideForTest;

  @visibleForTesting
  bool? skipCleanSlateCheckForTest;

  @visibleForTesting
  SimpleKeyPair? identityOverrideForTest;

  @visibleForTesting
  String? currentUserIdOverrideForTest;

  @visibleForTesting
  bool? debugForceRefreshCooldownOverride;

  FlutterSecureStorage get _effectiveStorage =>
      secureStorageOverrideForTest ?? _secureStorage;

  String? get _effectiveCurrentUserId =>
      currentUserIdOverrideForTest ?? _supabase.currentUserId;

  @visibleForTesting
  String? debugCachedPeerFingerprint(String roomId) =>
      _roomKeys[roomId]?.peerPublicKeyFingerprint;

  @visibleForTesting
  void debugSetForceRefreshTimestamp(String roomId, DateTime at) {
    _lastForceRefreshAt[roomId] = at;
  }

  @visibleForTesting
  void debugSetIdentityStateForTest({
    SimpleKeyPair? identity,
    String? publicKeyB64,
    bool isFreshKey = false,
    OwnIdentityFingerprintStatus? status,
  }) {
    _identity = identity;
    _identityPublicB64 = publicKeyB64;
    _isFreshKey = isFreshKey;
    if (status != null) {
      identityStatusNotifier.value = status;
    }
  }

  @visibleForTesting
  void resetCacheForTest() {
    _roomKeys.clear();
    _roomKeyInflight.clear();
    _lastForceRefreshAt.clear();
    _roomKeyGeneration.clear();
    _peerKeyGeneration.clear();
    _knownRoomsByPeer.clear();
    _globalKeyGeneration = 0;
    _needsPostResumeIdentityCheck = false;
    _inFlightReconcile = null;
    _identity = null;
    _identityPublicB64 = null;
    _isFreshKey = false;
    _ensureIdentityCompleter = null;
    identityStatusNotifier.value = const OwnIdentityFingerprintStatus(
      status: OwnIdentitySyncStatus.uninitialized,
    );
    resolvePeerIdOverrideForTest = null;
    listActiveRoomParticipantIdsOverrideForTest = null;
    roomTypeOverrideForTest = null;
    fetchPeerPublicKeyOverrideForTest = null;
    getPeerPublicKeysOverrideForTest = null;
    secureStorageOverrideForTest = null;
    fetchOwnProfileRowOverrideForTest = null;
    updateOwnProfileRowOverrideForTest = null;
    getEd25519PublicKeyB64OverrideForTest = null;
    skipCleanSlateCheckForTest = null;
    identityOverrideForTest = null;
    currentUserIdOverrideForTest = null;
    debugForceRefreshCooldownOverride = null;
  }

  /// True jika kunci yang saat ini aktif adalah kunci baru (freshly generated / pending publish).
  bool _isFreshKey = false;
  bool get isFreshKey => _isFreshKey;

  String? get myPublicKeyB64 => _identityPublicB64;

  String _storageKeyFor(String userId) => '$_privStorageKeyPrefix$userId';
  String _publishPendingKeyFor(String userId) =>
      '$_publishPendingKeyPrefix$userId';
  String _ed25519PublishPendingKeyFor(String userId) =>
      '$_ed25519PublishPendingKeyPrefix$userId';

  // ── Identitas ──────────────────────────────────────────────

  /// Pemeriksaan tri-state keberadaan identitas E2EE lokal (X25519):
  /// - [LocalIdentityStorageState.present]: ada & valid (seed 32 byte).
  /// - [LocalIdentityStorageState.provenAbsent]: terbukti tidak ada.
  /// - [LocalIdentityStorageState.error]: error baca storage atau data korup.
  Future<LocalIdentityStorageState> checkLocalIdentityState({
    String? userId,
  }) async {
    final uid = userId ?? _effectiveCurrentUserId;
    if (uid == null || uid.isEmpty) {
      return LocalIdentityStorageState.provenAbsent;
    }
    final String? raw;
    try {
      raw = await _effectiveStorage.read(key: _storageKeyFor(uid));
    } catch (e) {
      _logger.w('Gagal memeriksa state identitas X25519 lokal: $e');
      return LocalIdentityStorageState.error;
    }
    if (raw == null || raw.isEmpty) {
      return LocalIdentityStorageState.provenAbsent;
    }
    try {
      final bytes = base64Decode(raw);
      return bytes.length == 32
          ? LocalIdentityStorageState.present
          : LocalIdentityStorageState.error;
    } catch (_) {
      return LocalIdentityStorageState.error;
    }
  }

  /// Memeriksa apakah identitas E2EE lokal sudah tersedia di perangkat ini untuk [userId].
  /// Catatan: pemanggil onboarding/clean-slate WAJIB memakai [checkLocalIdentityState].
  Future<bool> hasLocalIdentity({String? userId}) async {
    return (await checkLocalIdentityState(userId: userId)) ==
        LocalIdentityStorageState.present;
  }

  /// Membaca kunci publik X25519 lokal (base64) HANYA bila sudah tersimpan di
  /// perangkat tanpa pernah membuat identitas baru (dipakai evaluasi retroaktif C27 / R10).
  Future<String?> readExistingLocalPublicKeyB64({
    required String userId,
  }) async {
    if (userId.isEmpty) return null;
    try {
      final raw = await _effectiveStorage.read(key: _storageKeyFor(userId));
      if (raw == null || raw.isEmpty) return null;
      final seed = base64Decode(raw);
      if (seed.length != 32) return null;
      final kp = await _x25519.newKeyPairFromSeed(seed);
      final pub = await kp.extractPublicKey();
      return base64Encode(pub.bytes);
    } catch (_) {
      return null;
    }
  }

  /// Menandai bahwa pemeriksaan identitas server vs lokal wajib dijalankan
  /// sebelum pengiriman jaringan berikutnya (mis. pasca foreground resume).
  void markPostResumeIdentityCheckRequired() {
    _requiredReconcileEpoch++;
    _needsPostResumeIdentityCheck = true;
  }

  /// Dipanggil saat aplikasi kembali ke foreground (`resumed`) atau saat
  /// konektivitas pulih. Selalu menandai pemeriksaan pra-kirim lalu menjalankan
  /// rekonsiliasi single-flight tanpa menelan konflik maupun error fetch.
  Future<OwnIdentityFingerprintStatus>
  onForegroundResumeOrConnectivity() async {
    markPostResumeIdentityCheckRequired();
    return reconcileOwnIdentityWithServer(triggeredByResume: true);
  }

  /// Gerbang clean-slate untuk publikasi identitas latar (C28 / R10):
  /// armed/pending/belum-dievaluasi-absen menahan publish identitas lama.
  Future<bool> _cleanSlateBlocksBackgroundPublish(
    String userId, {
    bool allowDuringPendingCleanSlate = false,
  }) async {
    if (allowDuringPendingCleanSlate) return false;
    if (skipCleanSlateCheckForTest == true) return false;
    return NewDeviceCleanSlateService.instance.shouldSkipBackgroundIdentityInit(
      userId,
    );
  }

  /// Gerbang eksplisit reset/resolusi sadar pengguna (C28): armed,
  /// pending, DAN belum-dievaluasi (tanpa keputusan + identitas lokal
  /// absen/error) menahan. Reset/publikasi tidak boleh mendahului
  /// evaluasi clean slate lalu menggeser cutoff identitas. Pengguna
  /// lama beridentitas utuh tanpa keputusan tetap boleh reset sadar.
  Future<bool> _cleanSlateBlocksExplicitIdentityAction(
    String userId,
  ) async {
    if (skipCleanSlateCheckForTest == true) return false;
    return NewDeviceCleanSlateService.instance
        .shouldSkipBackgroundIdentityInit(userId);
  }

  /// Memastikan identitas E2EE lokal tersedia untuk perangkat ini (device-only).
  /// - Membedakan **exception baca secure storage** (fail-closed sementara via
  ///   [E2eeStorageReadException], TIDAK generate+timpa) dari **identitas tidak ada**.
  /// - Jika flag persisten `publishPending` masih ada, publikasi kunci publik
  ///   segar diulang sampai server terverifikasi cocok (`.select()`).
  Future<void> ensureIdentity({
    bool allowDuringPendingCleanSlate = false,
  }) async {
    if (_identity != null) {
      if (identityStatusNotifier.value.isPublishPending) {
        await retryPendingIdentityPublishIfNeeded();
      }
      return;
    }
    // Lock: jika inisialisasi sedang berjalan, tunggu hingga selesai
    if (_ensureIdentityCompleter != null) {
      return _ensureIdentityCompleter!.future;
    }
    _ensureIdentityCompleter = Completer<void>();
    _ensureIdentityCompleter!.future.ignore();
    try {
      final userId = _effectiveCurrentUserId;
      if (userId == null || userId.isEmpty) {
        _ensureIdentityCompleter!.complete();
        return;
      }

      // 1. Coba muat dari secure storage lokal (error baca != tidak ada!)
      final String? raw;
      try {
        raw = await _effectiveStorage.read(key: _storageKeyFor(userId));
      } catch (e) {
        _logger.e(
          'Gagal membaca identitas dari secure storage (fail-closed)',
          error: e,
        );
        identityStatusNotifier.value = OwnIdentityFingerprintStatus(
          status: OwnIdentitySyncStatus.storageError,
          errorMessage:
              'Penyimpanan kunci perangkat sementara tidak dapat diakses.',
        );
        throw E2eeStorageReadException(
          'Gagal membaca kunci identitas perangkat dari penyimpanan aman.',
          e,
        );
      }

      if (raw != null && raw.isNotEmpty) {
        try {
          final bytes = base64Decode(raw);
          if (bytes.length != 32) {
            throw const FormatException('Panjang seed X25519 tidak valid');
          }
          await _loadIdentityFromBytes(bytes);
        } catch (e) {
          _logger.e(
            'Data identitas lokal korup (fail-closed, tidak ditimpa)',
            error: e,
          );
          identityStatusNotifier.value = OwnIdentityFingerprintStatus(
            status: OwnIdentitySyncStatus.storageError,
            errorMessage: 'Data kunci identitas lokal tidak dapat dibaca.',
          );
          throw E2eeStorageReadException(
            'Data kunci identitas perangkat rusak; tidak ditimpa otomatis.',
            e,
          );
        }
        String? pendingPub;
        try {
          pendingPub = await _effectiveStorage.read(
            key: _publishPendingKeyFor(userId),
          );
        } catch (e) {
          _logger.w('Gagal membaca penanda publishPending', error: e);
          identityStatusNotifier.value = OwnIdentityFingerprintStatus(
            status: OwnIdentitySyncStatus.storageError,
            localFingerprint: getPublicKeyFingerprint(_identityPublicB64 ?? ''),
            errorMessage:
                'Status sinkronisasi kunci perangkat sementara tidak dapat dibaca.',
          );
          throw E2eeStorageReadException(
            'Gagal membaca penanda publikasi kunci perangkat.',
            e,
          );
        }
        final isPending =
            pendingPub != null &&
            pendingPub.isNotEmpty &&
            pendingPub == _identityPublicB64;
        _isFreshKey = isPending;
        await _publishPublicKeyIfNeeded(
          force: isPending,
          allowDuringPendingCleanSlate: allowDuringPendingCleanSlate,
        );
        _ensureIdentityCompleter!.complete();
        return;
      }

      // 2. Gerbang balapan clean slate: jangan buat identitas baru dari jalur latar.
      final shouldDeferForCleanSlate = skipCleanSlateCheckForTest == true
          ? false
          : (!allowDuringPendingCleanSlate &&
                await NewDeviceCleanSlateService.instance
                    .shouldSkipBackgroundIdentityInit(userId));
      if (!allowDuringPendingCleanSlate && shouldDeferForCleanSlate) {
        _logger.i(
          'Melewati pembuatan identitas E2EE latar: clean slate perangkat baru tertunda.',
        );
        _ensureIdentityCompleter!.complete();
        return;
      }

      // 3. Identitas lokal benar-benar tidak ada (perangkat baru / instal ulang):
      _logger.i(
        'Identitas lokal tidak ditemukan; membuat identitas E2EE device-only baru.',
      );
      await _generateAndPublishIdentity(
        userId,
        allowDuringPendingCleanSlate: allowDuringPendingCleanSlate,
      );
      _ensureIdentityCompleter!.complete();
    } catch (e) {
      _ensureIdentityCompleter?.completeError(e);
      rethrow;
    } finally {
      _ensureIdentityCompleter = null;
    }
  }

  /// Mencoba ulang publikasi kunci publik segar yang tertunda (`publishPending`).
  /// Hanya mempublikasikan identitas lokal bila flag pending cocok dengannya;
  /// flag asing/basi tidak pernah memicu force-publish atau menimpa server.
  /// Aman dipanggil dari foreground resume maupun pemulihan konektivitas.
  Future<bool> retryPendingIdentityPublishIfNeeded() async {
    final userId = _effectiveCurrentUserId;
    if (userId == null || userId.isEmpty) return false;
    if (skipCleanSlateCheckForTest != true) {
      if (await NewDeviceCleanSlateService.instance
          .shouldSkipBackgroundIdentityInit(userId)) {
        return false;
      }
    }
    try {
      final status = await reconcileOwnIdentityWithServer();
      return status.isSynced;
    } catch (_) {
      return false;
    }
  }

  /// Rekonsiliasi single-flight identitas lokal (X25519 & Ed25519) terhadap server.
  /// - Mendeteksi konflik perangkat lama proses-hidup (saat resume/online/sebelum kirim).
  /// - Epoch pasca-resume mencegah panggilan baru menumpang putaran basi pra-resume.
  /// - Flag pending cocok -> retry publish terverifikasi `.select()`.
  /// - Flag pending asing/basi -> dibersihkan tanpa force-publish lalu dicek ulang vs server.
  /// - Fetch gagal -> status [OwnIdentitySyncStatus.unconfirmed] (bukan `synced`, tidak menimpa).
  Future<OwnIdentityFingerprintStatus> reconcileOwnIdentityWithServer({
    bool triggeredByResume = false,
  }) async {
    final existing = _inFlightReconcile;
    if (existing != null) {
      if (_inFlightReconcileEpoch >= _requiredReconcileEpoch) {
        return existing;
      }
      try {
        await existing;
      } catch (_) {}
      return reconcileOwnIdentityWithServer(
        triggeredByResume: triggeredByResume,
      );
    }

    final startEpoch = _requiredReconcileEpoch;
    _inFlightReconcileEpoch = startEpoch;
    final future = _reconcileOwnIdentityInternal(
      triggeredByResume: triggeredByResume,
      startEpoch: startEpoch,
    );
    _inFlightReconcile = future;
    future.whenComplete(() {
      if (identical(_inFlightReconcile, future)) {
        _inFlightReconcile = null;
      }
    });
    return future;
  }

  Future<OwnIdentityFingerprintStatus> _reconcileOwnIdentityInternal({
    bool triggeredByResume = false,
    required int startEpoch,
  }) async {
    final userId = _effectiveCurrentUserId;
    if (userId == null || userId.isEmpty) {
      return const OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.uninitialized,
      );
    }

    if (_identity == null) {
      if (skipCleanSlateCheckForTest != true &&
          await NewDeviceCleanSlateService.instance
              .shouldSkipBackgroundIdentityInit(userId)) {
        return const OwnIdentityFingerprintStatus(
          status: OwnIdentitySyncStatus.uninitialized,
        );
      }
      try {
        await ensureIdentity();
      } on E2eeStorageReadException catch (e) {
        final next = OwnIdentityFingerprintStatus(
          status: OwnIdentitySyncStatus.storageError,
          errorMessage: e.message,
        );
        identityStatusNotifier.value = next;
        return next;
      } on E2eeIdentityConflictException catch (e) {
        final next = OwnIdentityFingerprintStatus(
          status: OwnIdentitySyncStatus.conflictWithServer,
          localFingerprint: e.localFingerprint,
          serverFingerprint: e.serverFingerprint,
        );
        identityStatusNotifier.value = next;
        if (startEpoch == _requiredReconcileEpoch) {
          _needsPostResumeIdentityCheck = false;
        }
        return next;
      } catch (e) {
        final next = OwnIdentityFingerprintStatus(
          status: OwnIdentitySyncStatus.unconfirmed,
          errorMessage: e.toString(),
        );
        identityStatusNotifier.value = next;
        return next;
      }
    }

    final pubB64 = _identityPublicB64;
    if (pubB64 == null || pubB64.isEmpty) {
      return identityStatusNotifier.value;
    }
    if (await _cleanSlateBlocksBackgroundPublish(userId)) {
      return const OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.uninitialized,
      );
    }
    final localFp = getPublicKeyFingerprint(pubB64);

    String? pendingX;
    try {
      pendingX = await _effectiveStorage.read(
        key: _publishPendingKeyFor(userId),
      );
    } catch (e) {
      final next = OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.storageError,
        localFingerprint: localFp,
        errorMessage:
            'Status sinkronisasi kunci perangkat sementara tidak dapat dibaca.',
      );
      identityStatusNotifier.value = next;
      return next;
    }

    final hasForeignXPending =
        pendingX != null && pendingX.isNotEmpty && pendingX != pubB64;
    var xPendingMatches =
        pendingX != null && pendingX.isNotEmpty && pendingX == pubB64;
    if (hasForeignXPending) {
      // Flag asing/basi: DILARANG force-publish. Bersihkan flag asing bila bisa
      // dan lanjutkan perbandingan server biasa (sehingga konflik terdeteksi).
      await _clearPublishPending(userId);
      xPendingMatches = false;
      _isFreshKey = false;
    }

    String? ed25519PubB64;
    if (getEd25519PublicKeyB64OverrideForTest != null) {
      ed25519PubB64 = await getEd25519PublicKeyB64OverrideForTest!();
    } else if (identityOverrideForTest == null) {
      try {
        final edBytes = await GroupE2eeService.instance.getIdentityPublicKey(
          userId: userId,
        );
        ed25519PubB64 = base64Encode(edBytes);
      } on E2eeStorageReadException catch (e) {
        final next = OwnIdentityFingerprintStatus(
          status: OwnIdentitySyncStatus.storageError,
          localFingerprint: localFp,
          errorMessage: e.message,
        );
        identityStatusNotifier.value = next;
        return next;
      } catch (e) {
        _logger.w('Gagal mengekstrak ed25519 identity key: $e');
      }
    }

    String? pendingEd;
    if (ed25519PubB64 != null && ed25519PubB64.isNotEmpty) {
      try {
        pendingEd = await _effectiveStorage.read(
          key: _ed25519PublishPendingKeyFor(userId),
        );
      } catch (e) {
        final next = OwnIdentityFingerprintStatus(
          status: OwnIdentitySyncStatus.storageError,
          localFingerprint: localFp,
          errorMessage:
              'Status sinkronisasi kunci Ed25519 sementara tidak dapat dibaca.',
        );
        identityStatusNotifier.value = next;
        return next;
      }
      if (pendingEd != null &&
          pendingEd.isNotEmpty &&
          pendingEd != ed25519PubB64) {
        await _clearEd25519PublishPending(userId);
        pendingEd = null;
      }
    }

    final shouldForceXPublish =
        xPendingMatches ||
        (_isFreshKey && identityStatusNotifier.value.isPublishPending);
    if (shouldForceXPublish) {
      await _publishPublicKeyIfNeeded(
        force: true,
        knownEd25519PubB64: ed25519PubB64,
        ed25519PendingMatches: pendingEd != null && pendingEd == ed25519PubB64,
      );
      final result = identityStatusNotifier.value;
      if ((result.isSynced || result.isConflict) &&
          startEpoch == _requiredReconcileEpoch) {
        _needsPostResumeIdentityCheck = false;
      }
      return result;
    }

    await _publishPublicKeyIfNeeded(
      force: false,
      knownEd25519PubB64: ed25519PubB64,
      ed25519PendingMatches: pendingEd != null && pendingEd == ed25519PubB64,
    );
    final result = identityStatusNotifier.value;
    if ((result.isSynced || result.isConflict) &&
        startEpoch == _requiredReconcileEpoch) {
      _needsPostResumeIdentityCheck = false;
    }
    return result;
  }

  Future<void> _loadIdentityFromBytes(List<int> privateBytes) async {
    _identity = await _x25519.newKeyPairFromSeed(privateBytes);
    final pub = await _identity!.extractPublicKey();
    _identityPublicB64 = base64Encode(pub.bytes);
  }

  Future<void> _generateAndPublishIdentity(
    String userId, {
    bool rethrowOnFailure = false,
    bool allowDuringPendingCleanSlate = false,
  }) async {
    if (await _cleanSlateBlocksBackgroundPublish(
      userId,
      allowDuringPendingCleanSlate: allowDuringPendingCleanSlate,
    )) {
      if (rethrowOnFailure) {
        throw E2eeUnavailableException(
          'Pembuatan identitas ditahan sampai pemeriksaan perangkat baru selesai.',
        );
      }
      return;
    }
    bool privateKeySaved = false;
    try {
      _logger.w('Generating new E2EE identity for user $userId');
      final candidateIdentity = await _x25519.newKeyPair();
      final privBytes = await candidateIdentity.extractPrivateKeyBytes();
      final pub = await candidateIdentity.extractPublicKey();
      final pubB64 = base64Encode(pub.bytes);

      // D4a: Tulis kunci privat ke secure storage SEBELUM memasang state in-memory.
      await _effectiveStorage.write(
        key: _storageKeyFor(userId),
        value: base64Encode(privBytes),
      );
      privateKeySaved = true;

      _identity = candidateIdentity;
      _identityPublicB64 = pubB64;
      _isFreshKey = true;

      // Simpan penanda persisten SEBELUM publish jaringan agar restart sesudah
      // publish gagal tetap mengulang publish kunci segar (bukan terjebak guard).
      try {
        await _effectiveStorage.write(
          key: _publishPendingKeyFor(userId),
          value: pubB64,
        );
      } catch (e) {
        _logger.w(
          'Gagal menulis penanda publishPending untuk $userId',
          error: e,
        );
        identityStatusNotifier.value = OwnIdentityFingerprintStatus(
          status: OwnIdentitySyncStatus.publishPending,
          localFingerprint: getPublicKeyFingerprint(pubB64),
          errorMessage:
              'Identitas lokal tersimpan; penanda sinkronisasi tertunda dan akan dicoba ulang.',
        );
        if (rethrowOnFailure) rethrow;
        return;
      }

      _logger.i('Successfully generated and saved new E2EE identity');
      identityStatusNotifier.value = OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.publishPending,
        localFingerprint: getPublicKeyFingerprint(pubB64),
      );
      await _publishPublicKeyIfNeeded(
        force: true,
        rethrowOnFailure: rethrowOnFailure,
        allowDuringPendingCleanSlate: allowDuringPendingCleanSlate,
      );
    } catch (e) {
      if (!privateKeySaved) {
        // D4a/D4c: Jangan biarkan kandidat gagal meracuni state identitas.
        _identity = null;
        _identityPublicB64 = null;
        _isFreshKey = false;
        identityStatusNotifier.value = OwnIdentityFingerprintStatus(
          status: OwnIdentitySyncStatus.storageError,
          errorMessage: 'Gagal menyimpan kunci identitas perangkat.',
        );
      }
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
    @visibleForTesting
    Future<void> Function(String userId)? deleteLocalKeyForTest,
    @visibleForTesting
    Future<void> Function(String userId)? resetGroupIdentityForTest,
    @visibleForTesting
    Future<void> Function(String userId)? publishIdentityForTest,
  }) async {
    final userId = userIdForTest ?? _supabase.currentUserId;
    if (userId == null || userId.isEmpty) return;
    if (await _cleanSlateBlocksExplicitIdentityAction(userId)) {
      throw E2eeUnavailableException(
        'Reset identitas ditahan sampai penyiapan perangkat baru selesai.',
      );
    }

    _logger.w(
      '⚠️ Force reset E2EE identity for user $userId — '
      'pesan lama tidak akan bisa dibaca lagi.',
    );

    final eventMarker = _generateE2eeResetEventMarker();
    await PasswordChangeAlertListener.recordLocalSecurityEventPersisted(
      userId,
      eventMarker,
    );

    final patchFn =
        profilePatchForTest ??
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
      await GroupE2eeService.instance.resetIdentity(
        userId: userId,
        allowDuringPendingCleanSlate: true,
      );
    }

    // Generate & publikasikan kunci baru (propagate kegagalan)
    if (publishIdentityForTest != null) {
      await publishIdentityForTest(userId);
    } else {
      await _generateAndPublishIdentity(
        userId,
        rethrowOnFailure: true,
        allowDuringPendingCleanSlate: true,
      );
    }
  }

  Future<Map<String, dynamic>?> _fetchOwnProfileRow(String userId) async {
    if (fetchOwnProfileRowOverrideForTest != null) {
      return fetchOwnProfileRowOverrideForTest!(userId);
    }
    return _supabase.client
        .from('profiles')
        .select('e2ee_public_key, ed25519_identity_key, e2ee_key_updated_at')
        .eq('id', userId)
        .maybeSingle();
  }

  Future<Map<String, dynamic>?> _updateOwnProfileRowVerified(
    String userId,
    Map<String, dynamic> patch, {
    required String selectColumns,
  }) async {
    if (updateOwnProfileRowOverrideForTest != null) {
      return updateOwnProfileRowOverrideForTest!(userId, patch);
    }
    return _supabase.client
        .from('profiles')
        .update(patch)
        .eq('id', userId)
        .select(selectColumns)
        .maybeSingle();
  }

  Future<String?> _readLocalEd25519PublicKeyB64(
    String userId, {
    bool allowDuringPendingCleanSlate = false,
  }) async {
    if (getEd25519PublicKeyB64OverrideForTest != null) {
      return getEd25519PublicKeyB64OverrideForTest!();
    }
    try {
      final ed25519PubBytes = await GroupE2eeService.instance
          .getIdentityPublicKey(
            userId: userId,
            allowDuringPendingCleanSlate: allowDuringPendingCleanSlate,
          );
      return base64Encode(ed25519PubBytes);
    } on E2eeStorageReadException catch (e) {
      if (!GroupE2eeService.instance.hasSecureStorageOverride &&
          e.cause != null &&
          e.cause.toString().contains('MissingPluginException')) {
        return null;
      }
      rethrow;
    } catch (e) {
      _logger.w('Gagal mengekstrak ed25519 identity key: $e');
      return null;
    }
  }

  Future<bool> _persistPublishPending(String userId, String pubB64) async {
    var persisted = true;
    try {
      await _effectiveStorage.write(
        key: _publishPendingKeyFor(userId),
        value: pubB64,
      );
    } catch (e) {
      persisted = false;
      _logger.w('Gagal menyimpan status publishPending', error: e);
    }
    identityStatusNotifier.value = OwnIdentityFingerprintStatus(
      status: OwnIdentitySyncStatus.publishPending,
      localFingerprint: getPublicKeyFingerprint(pubB64),
      serverFingerprint: identityStatusNotifier.value.serverFingerprint,
      errorMessage: persisted
          ? null
          : 'Penanda sinkronisasi kunci belum tersimpan di perangkat.',
    );
    return persisted;
  }

  Future<bool> _clearPublishPending(String userId) async {
    try {
      await _effectiveStorage.delete(key: _publishPendingKeyFor(userId));
      return true;
    } catch (e) {
      _logger.w('Gagal menghapus status publishPending', error: e);
      return false;
    }
  }

  Future<bool> _persistEd25519PublishPending(
    String userId,
    String ed25519PubB64,
  ) async {
    try {
      await _effectiveStorage.write(
        key: _ed25519PublishPendingKeyFor(userId),
        value: ed25519PubB64,
      );
      return true;
    } catch (e) {
      _logger.w('Gagal menyimpan status publishPending Ed25519', error: e);
      return false;
    }
  }

  Future<bool> _clearEd25519PublishPending(String userId) async {
    try {
      await _effectiveStorage.delete(key: _ed25519PublishPendingKeyFor(userId));
      return true;
    } catch (e) {
      _logger.w('Gagal menghapus status publishPending Ed25519', error: e);
      return false;
    }
  }

  Future<bool> _publishEd25519IfPossible({
    required String userId,
    required String ed25519PubB64,
    bool allowDuringPendingCleanSlate = false,
  }) async {
    if (await _cleanSlateBlocksBackgroundPublish(
      userId,
      allowDuringPendingCleanSlate: allowDuringPendingCleanSlate,
    )) {
      return false;
    }
    try {
      final updated = updateOwnProfileRowOverrideForTest != null
          ? await updateOwnProfileRowOverrideForTest!(userId, {
              'ed25519_identity_key': ed25519PubB64,
            })
          : await _supabase.client
              .from('profiles')
              .update({'ed25519_identity_key': ed25519PubB64})
              .eq('id', userId)
              .select('id, ed25519_identity_key')
              .maybeSingle();
      if (updated == null || updated['ed25519_identity_key'] != ed25519PubB64) {
        _logger.w(
          'Verifikasi publish ed25519_identity_key tidak cocok atau 0 baris.',
        );
        await _persistEd25519PublishPending(userId, ed25519PubB64);
        return false;
      }
      return await _clearEd25519PublishPending(userId);
    } catch (e) {
      _logger.w(
        'Gagal memperbarui ed25519_identity_key di profil secara terpisah',
        error: e,
      );
      await _persistEd25519PublishPending(userId, ed25519PubB64);
      return false;
    }
  }

  Future<void> _publishPublicKeyIfNeeded({
    bool force = false,
    bool rethrowOnFailure = false,
    String? knownEd25519PubB64,
    bool ed25519PendingMatches = false,
    bool allowDuringPendingCleanSlate = false,
  }) async {
    final userId = _effectiveCurrentUserId;
    final pubB64 = _identityPublicB64;
    if (userId == null || userId.isEmpty || pubB64 == null) return;
    if (await _cleanSlateBlocksBackgroundPublish(
      userId,
      allowDuringPendingCleanSlate: allowDuringPendingCleanSlate,
    )) {
      identityStatusNotifier.value = OwnIdentityFingerprintStatus(
        status: _isFreshKey
            ? OwnIdentitySyncStatus.publishPending
            : OwnIdentitySyncStatus.unconfirmed,
        localFingerprint: getPublicKeyFingerprint(pubB64),
        errorMessage:
            'Publikasi kunci ditahan sampai pemeriksaan perangkat baru selesai.',
      );
      if (rethrowOnFailure) {
        throw E2eeUnavailableException(
          'Publikasi kunci ditahan sampai pemeriksaan perangkat baru selesai.',
        );
      }
      return;
    }

    final localFp = getPublicKeyFingerprint(pubB64);
    final String? ed25519PubB64;
    try {
      ed25519PubB64 =
          knownEd25519PubB64 ??
          await _readLocalEd25519PublicKeyB64(
            userId,
            allowDuringPendingCleanSlate: allowDuringPendingCleanSlate,
          );
    } on E2eeStorageReadException catch (e) {
      identityStatusNotifier.value = OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.storageError,
        localFingerprint: localFp,
        errorMessage: e.message,
      );
      return;
    }

    if (!force) {
      try {
        final row = await _fetchOwnProfileRow(userId);
        if (row == null) {
          identityStatusNotifier.value = OwnIdentityFingerprintStatus(
            status: OwnIdentitySyncStatus.unconfirmed,
            localFingerprint: localFp,
            errorMessage: 'Profil server belum dapat diverifikasi.',
          );
          return;
        }
        final serverPub = row['e2ee_public_key'] as String?;
        final serverEd = row['ed25519_identity_key'] as String?;
        if (serverPub == null || serverPub.isEmpty) {
          identityStatusNotifier.value = OwnIdentityFingerprintStatus(
            status: _isFreshKey
                ? OwnIdentitySyncStatus.publishPending
                : OwnIdentitySyncStatus.serverMissing,
            localFingerprint: localFp,
            serverFingerprint: null,
          );
          return;
        }
        // Guard eksplisit (bukan jebakan senyap): jika kunci lokal lama
        // (!isFreshKey && tidak publishPending) berbeda dari server, tampilkan
        // konflik terang dan blokir kirim/terima sampai pilihan sadar pengguna.
        if (!_isFreshKey && serverPub != pubB64) {
          final serverFp = getPublicKeyFingerprint(serverPub);
          identityStatusNotifier.value = OwnIdentityFingerprintStatus(
            status: OwnIdentitySyncStatus.conflictWithServer,
            localFingerprint: localFp,
            serverFingerprint: serverFp,
          );
          _logger.w(
            'Konflik identitas v1: kunci publik server berbeda dari perangkat lokal.',
          );
          if (rethrowOnFailure) {
            throw E2eeIdentityConflictException(
              localFingerprint: localFp,
              serverFingerprint: serverFp,
            );
          }
          return;
        }
        if (serverPub == pubB64) {
          final xCleared = await _clearPublishPending(userId);
          var edOk = true;
          if (ed25519PubB64 != null && ed25519PubB64.isNotEmpty) {
            if (serverEd == ed25519PubB64) {
              edOk = await _clearEd25519PublishPending(userId);
            } else if (serverEd == null ||
                serverEd.isEmpty ||
                ed25519PendingMatches) {
              edOk = await _publishEd25519IfPossible(
                userId: userId,
                ed25519PubB64: ed25519PubB64,
                allowDuringPendingCleanSlate: allowDuringPendingCleanSlate,
              );
            } else {
              // Server punya Ed25519 berbeda tanpa pending cocok -> konflik!
              identityStatusNotifier.value = OwnIdentityFingerprintStatus(
                status: OwnIdentitySyncStatus.conflictWithServer,
                localFingerprint: localFp,
                serverFingerprint: localFp,
              );
              return;
            }
          }
          if (!xCleared || !edOk) {
            identityStatusNotifier.value = OwnIdentityFingerprintStatus(
              status: OwnIdentitySyncStatus.publishPending,
              localFingerprint: localFp,
              serverFingerprint: localFp,
            );
            return;
          }
          _isFreshKey = false;
          identityStatusNotifier.value = OwnIdentityFingerprintStatus(
            status: OwnIdentitySyncStatus.synced,
            localFingerprint: localFp,
            serverFingerprint: localFp,
          );
          return;
        }
      } catch (e) {
        if (e is E2eeIdentityConflictException) rethrow;
        _logger.w('Gagal memeriksa kunci publik yang ada', error: e);
        identityStatusNotifier.value = OwnIdentityFingerprintStatus(
          status: _isFreshKey
              ? OwnIdentitySyncStatus.publishPending
              : OwnIdentitySyncStatus.unconfirmed,
          localFingerprint: localFp,
          serverFingerprint: identityStatusNotifier.value.serverFingerprint,
          errorMessage: e.toString(),
        );
        return;
      }
    }

    // C27 / R10: retry publish-pending kunci yang SUDAH terbit di server
    // tidak boleh menggeser `e2ee_key_updated_at` (cutoff retroaktif) maju.
    try {
      final existingRow = await _fetchOwnProfileRow(userId);
      if (existingRow != null && existingRow['e2ee_public_key'] == pubB64) {
        final clearedX = await _clearPublishPending(userId);
        var edOk = true;
        if (ed25519PubB64 != null && ed25519PubB64.isNotEmpty) {
          final serverEd = existingRow['ed25519_identity_key'] as String?;
          edOk = serverEd == ed25519PubB64
              ? await _clearEd25519PublishPending(userId)
              : await _publishEd25519IfPossible(
                  userId: userId,
                  ed25519PubB64: ed25519PubB64,
                  allowDuringPendingCleanSlate: allowDuringPendingCleanSlate,
                );
        }
        identityStatusNotifier.value = OwnIdentityFingerprintStatus(
          status: (clearedX && edOk)
              ? OwnIdentitySyncStatus.synced
              : OwnIdentitySyncStatus.publishPending,
          localFingerprint: localFp,
          serverFingerprint: localFp,
        );
        if (clearedX && edOk) _isFreshKey = false;
        return;
      }
    } catch (e) {
      if (e is E2eeIdentityConflictException) rethrow;
      await _persistPublishPending(userId, pubB64);
      _logger.w('Gagal memeriksa kunci server sebelum publish paksa', error: e);
      if (rethrowOnFailure) rethrow;
      return;
    }

    try {
      final updated = await _updateOwnProfileRowVerified(userId, {
          'e2ee_public_key': pubB64,
          'e2ee_key_updated_at': DateTime.now().toUtc().toIso8601String(),
      }, selectColumns: 'id, e2ee_public_key');
      final matched =
          updated != null &&
          (updated['id'] == null || updated['id'] == userId) &&
          updated['e2ee_public_key'] == pubB64;
      if (!matched) {
        await _persistPublishPending(userId, pubB64);
        final err = StateError(
          'Publish e2ee_public_key mengembalikan 0 baris atau tidak cocok.',
        );
        _logger.w(err.message);
        if (rethrowOnFailure) throw err;
        return;
      }
      final clearedX = await _clearPublishPending(userId);
      var edOk = true;
      if (ed25519PubB64 != null && ed25519PubB64.isNotEmpty) {
        edOk = await _publishEd25519IfPossible(
          userId: userId,
          ed25519PubB64: ed25519PubB64,
          allowDuringPendingCleanSlate: allowDuringPendingCleanSlate,
        );
      }
      if (!clearedX || !edOk) {
        identityStatusNotifier.value = OwnIdentityFingerprintStatus(
          status: OwnIdentitySyncStatus.publishPending,
          localFingerprint: localFp,
          serverFingerprint: localFp,
        );
        return;
      }
      _isFreshKey = false;
      identityStatusNotifier.value = OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.synced,
        localFingerprint: localFp,
        serverFingerprint: localFp,
      );
    } catch (e) {
      await _persistPublishPending(userId, pubB64);
      _logger.e('Gagal memperbarui kunci publik X25519 di profil', error: e);
      if (rethrowOnFailure) rethrow;
      return;
    }
  }

  /// Resolusi sadar pilihan pengguna saat konflik identitas v1:
  /// mempublikasikan kunci perangkat ini ke server dengan penanda
  /// `E2EE_IDENTITY_RESET:` dan memverifikasi baris kembali via `.select()`.
  Future<void> resolveIdentityConflictByPublishingThisDevice() async {
    final userId = _effectiveCurrentUserId;
    if (userId == null || userId.isEmpty) {
      throw E2eeUnavailableException('Sesi pengguna tidak aktif.');
    }
    // Gerbang SEBELUM ensureIdentity: resolusi konflik tidak boleh
    // membuat/menerbitkan identitas pra-evaluasi clean slate (C28).
    if (await _cleanSlateBlocksExplicitIdentityAction(userId)) {
      throw E2eeUnavailableException(
        'Publikasi kunci ditahan sampai penyiapan perangkat baru selesai.',
      );
    }
    if (_identity == null) {
      await ensureIdentity();
    }
    final pubB64 = _identityPublicB64;
    if (pubB64 == null || pubB64.isEmpty) {
      throw E2eeUnavailableException('Kunci identitas lokal belum tersedia.');
    }
    final existingRow = await _fetchOwnProfileRow(userId);
    if (existingRow != null && existingRow['e2ee_public_key'] == pubB64) {
      // Sudah kunci perangkat ini: jangan geser cutoff `e2ee_key_updated_at`.
      await _clearPublishPending(userId);
      final fp = getPublicKeyFingerprint(pubB64);
      _isFreshKey = false;
      identityStatusNotifier.value = OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.synced,
        localFingerprint: fp,
        serverFingerprint: fp,
      );
      invalidateAllRoomKeys();
      return;
    }
    final eventMarker = _generateE2eeResetEventMarker();
    await PasswordChangeAlertListener.recordLocalSecurityEventPersisted(
      userId,
      eventMarker,
    );
    final updated = await _updateOwnProfileRowVerified(userId, {
        'e2ee_public_key': pubB64,
        'e2ee_key_updated_at': DateTime.now().toUtc().toIso8601String(),
        'last_security_event': eventMarker,
    }, selectColumns: 'id, e2ee_public_key, last_security_event');
    if (updated == null ||
        updated['e2ee_public_key'] != pubB64 ||
        updated['last_security_event'] != eventMarker) {
      throw StateError(
        'Gagal mempublikasikan kunci perangkat ini: respons server tidak cocok atau 0 baris.',
      );
    }
    final clearedX = await _clearPublishPending(userId);
    final fp = getPublicKeyFingerprint(pubB64);
    String? ed25519PubB64;
    try {
      ed25519PubB64 = await _readLocalEd25519PublicKeyB64(userId);
    } on E2eeStorageReadException catch (e) {
      identityStatusNotifier.value = OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.storageError,
        localFingerprint: fp,
        serverFingerprint: fp,
        errorMessage: e.message,
      );
      rethrow;
    }
    var edOk = true;
    if (ed25519PubB64 != null && ed25519PubB64.isNotEmpty) {
      edOk = await _publishEd25519IfPossible(
        userId: userId,
        ed25519PubB64: ed25519PubB64,
      );
    }
    if (!clearedX || !edOk) {
      identityStatusNotifier.value = OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.publishPending,
        localFingerprint: fp,
        serverFingerprint: fp,
      );
      invalidateAllRoomKeys();
      return;
    }
    _isFreshKey = false;
    identityStatusNotifier.value = OwnIdentityFingerprintStatus(
      status: OwnIdentitySyncStatus.synced,
      localFingerprint: fp,
      serverFingerprint: fp,
    );
    invalidateAllRoomKeys();
  }

  /// Mengambil fingerprint dari private key lokal yang dimuat di perangkat ini
  /// dan membandingkannya dengan fingerprint kunci publik saya di server.
  Future<OwnIdentityFingerprintStatus> inspectOwnIdentityFingerprints({
    bool refreshServer = true,
  }) async {
    final userId = _effectiveCurrentUserId;
    if (userId == null || userId.isEmpty) {
      return const OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.uninitialized,
      );
    }
    if (_identity == null) {
      await ensureIdentity();
    }
    final localPubB64 = _identityPublicB64;
    if (localPubB64 == null || localPubB64.isEmpty) {
      return identityStatusNotifier.value;
    }
    final localFp = getPublicKeyFingerprint(localPubB64);
    if (!refreshServer) {
      return identityStatusNotifier.value.localFingerprint.isNotEmpty
          ? identityStatusNotifier.value
          : OwnIdentityFingerprintStatus(
              status: OwnIdentitySyncStatus.uninitialized,
              localFingerprint: localFp,
            );
    }
    try {
      final row = await _fetchOwnProfileRow(userId);
      final serverPub = row?['e2ee_public_key'] as String?;
      if (serverPub == null || serverPub.isEmpty) {
        final next = OwnIdentityFingerprintStatus(
          status: _isFreshKey
              ? OwnIdentitySyncStatus.publishPending
              : OwnIdentitySyncStatus.serverMissing,
          localFingerprint: localFp,
          serverFingerprint: null,
        );
        identityStatusNotifier.value = next;
        return next;
      }
      final serverFp = getPublicKeyFingerprint(serverPub);
      if (serverPub == localPubB64) {
        final clearedX = await _clearPublishPending(userId);
        if (!clearedX) {
          final next = OwnIdentityFingerprintStatus(
            status: OwnIdentitySyncStatus.publishPending,
            localFingerprint: localFp,
            serverFingerprint: serverFp,
          );
          identityStatusNotifier.value = next;
          return next;
        }
        String? ed25519PubB64;
        try {
          ed25519PubB64 = await _readLocalEd25519PublicKeyB64(userId);
        } on E2eeStorageReadException catch (e) {
          final next = OwnIdentityFingerprintStatus(
            status: OwnIdentitySyncStatus.storageError,
            localFingerprint: localFp,
            serverFingerprint: serverFp,
            errorMessage: e.message,
          );
          identityStatusNotifier.value = next;
          return next;
        }
        if (ed25519PubB64 != null && ed25519PubB64.isNotEmpty) {
          String? pendingEd;
          try {
            pendingEd = await _effectiveStorage.read(
              key: _ed25519PublishPendingKeyFor(userId),
            );
          } catch (_) {
            final next = OwnIdentityFingerprintStatus(
              status: OwnIdentitySyncStatus.storageError,
              localFingerprint: localFp,
              serverFingerprint: serverFp,
              errorMessage:
                  'Status sinkronisasi kunci Ed25519 sementara tidak dapat dibaca.',
            );
            identityStatusNotifier.value = next;
            return next;
          }
          final serverEd = row?['ed25519_identity_key'] as String?;
          if (serverEd == ed25519PubB64) {
            final clearedEd = await _clearEd25519PublishPending(userId);
            if (!clearedEd) {
              final next = OwnIdentityFingerprintStatus(
                status: OwnIdentitySyncStatus.publishPending,
                localFingerprint: localFp,
                serverFingerprint: serverFp,
              );
              identityStatusNotifier.value = next;
              return next;
            }
          } else if (serverEd == null ||
              serverEd.isEmpty ||
              pendingEd == ed25519PubB64) {
            final next = OwnIdentityFingerprintStatus(
              status: OwnIdentitySyncStatus.publishPending,
              localFingerprint: localFp,
              serverFingerprint: serverFp,
            );
            identityStatusNotifier.value = next;
            return next;
          } else {
            final next = OwnIdentityFingerprintStatus(
              status: OwnIdentitySyncStatus.conflictWithServer,
              localFingerprint: localFp,
              serverFingerprint: serverFp,
            );
            identityStatusNotifier.value = next;
            return next;
          }
        }
        _isFreshKey = false;
        final next = OwnIdentityFingerprintStatus(
          status: OwnIdentitySyncStatus.synced,
          localFingerprint: localFp,
          serverFingerprint: serverFp,
        );
        identityStatusNotifier.value = next;
        return next;
      }
      final pendingPub = await _effectiveStorage.read(
        key: _publishPendingKeyFor(userId),
      );
      final isPending =
          pendingPub != null &&
          pendingPub.isNotEmpty &&
          pendingPub == localPubB64;
      final next = OwnIdentityFingerprintStatus(
        status: isPending
            ? OwnIdentitySyncStatus.publishPending
            : OwnIdentitySyncStatus.conflictWithServer,
        localFingerprint: localFp,
        serverFingerprint: serverFp,
      );
      identityStatusNotifier.value = next;
      return next;
    } catch (e) {
      final next = OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.unconfirmed,
        localFingerprint: localFp,
        serverFingerprint: identityStatusNotifier.value.serverFingerprint,
        errorMessage: e.toString(),
      );
      identityStatusNotifier.value = next;
      return next;
    }
  }

  /// Verifikasi 1:1 v1 anti-TOCTOU: fetch ulang kunci publik lawan segar dari
  /// server dan bandingkan persis dengan fingerprint yang sedang ditampilkan
  /// sebelum memanggil `markVerified`.
  /// - Bila server memiliki kunci Ed25519 tetapi `displayedEd25519Fingerprint`
  ///   kosong (tidak pernah ditampilkan kepada pengguna), verifikasi DITOLAK
  ///   dan kunci segar dikembalikan agar UI menampilkannya terlebih dahulu.
  Future<
    ({
    bool verified,
    bool changedMidFlight,
    bool emptyFingerprint,
    String freshX25519Fingerprint,
    String freshEd25519Fingerprint,
    OwnIdentityFingerprintStatus ownStatus,
    })
  >
  verifyPeerDirectV1KeyStrict({
    required String ownerUserId,
    required String peerUserId,
    required String displayedX25519Fingerprint,
    String? displayedEd25519Fingerprint,
    E2eeKeyTrustService? trustService,
    bool deferMarkVerified = false,
  }) async {
    final ownStatus = await inspectOwnIdentityFingerprints(refreshServer: true);
    if (ownStatus.isConflict) {
      throw E2eeIdentityConflictException(
        localFingerprint: ownStatus.localFingerprint,
        serverFingerprint: ownStatus.serverFingerprint ?? '',
      );
    }
    if (ownStatus.isStorageError) {
      throw E2eeStorageReadException(
        ownStatus.errorMessage ??
            'Penyimpanan kunci perangkat sementara tidak dapat diakses.',
      );
    }
    final freshKeys = await getPeerPublicKeys(peerUserId);
    final freshXPub = freshKeys.x25519PublicKey;
    final freshEdPub = freshKeys.ed25519IdentityKey;
    final freshXFp = (freshXPub != null && freshXPub.isNotEmpty)
        ? getPublicKeyFingerprint(freshXPub)
        : '';
    final freshEdFp = (freshEdPub != null && freshEdPub.isNotEmpty)
        ? getPublicKeyFingerprint(freshEdPub)
        : '';
    final expectedX = displayedX25519Fingerprint.trim();
    final expectedEd = displayedEd25519Fingerprint?.trim() ?? '';
    // C19/R7 jalur 1:1: sidik jari segar kosong/tak terambil (atau yang
    // ditampilkan kosong) adalah kegagalan muat, BUKAN changedMidFlight
    // ber-sidik-jari-kosong dan bukan sukses.
    if (freshXFp.isEmpty ||
        expectedX.isEmpty ||
        (expectedEd.isNotEmpty && freshEdFp.isEmpty)) {
      return (
        verified: false,
        changedMidFlight: false,
        emptyFingerprint: true,
        freshX25519Fingerprint: freshXFp,
        freshEd25519Fingerprint: freshEdFp,
        ownStatus: ownStatus,
      );
    }
    final xMatches =
        expectedX.isNotEmpty && freshXFp.isNotEmpty && freshXFp == expectedX;
    final edMatches = freshEdFp.isEmpty
        ? expectedEd.isEmpty
        : (expectedEd.isNotEmpty && freshEdFp == expectedEd);
    if (!xMatches || !edMatches) {
      return (
        verified: false,
        changedMidFlight: true,
        emptyFingerprint: false,
        freshX25519Fingerprint: freshXFp,
        freshEd25519Fingerprint: freshEdFp,
        ownStatus: ownStatus,
      );
    }
    // C19: pemanggil yang juga memulihkan grup bersama menunda markVerified
    // 1:1 sampai recover grup selesai — trust tidak boleh terverifikasi
    // mendahului grup cloaked/gagal yang belum diakui sesi ini.
    if (!deferMarkVerified) {
      await (trustService ?? E2eeKeyTrustService.instance).markVerified(
        ownerUserId: ownerUserId,
        peerUserId: peerUserId,
        currentFingerprint: freshXFp,
        currentEd25519Fingerprint: freshEdFp.isNotEmpty ? freshEdFp : null,
        namespace: KeyTrustNamespace.v1,
      );
      invalidateRoomKeysForPeer(peerUserId);
    }
    return (
      verified: true,
      changedMidFlight: false,
      emptyFingerprint: false,
      freshX25519Fingerprint: freshXFp,
      freshEd25519Fingerprint: freshEdFp,
      ownStatus: ownStatus,
    );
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

  /// Invalidate seluruh cache kunci room, derivasi in-flight, dan cooldown
  /// yang terikat ke [peerUserId] (termasuk room yang belum sempat masuk cache).
  void invalidateRoomKeysForPeer(String peerUserId) {
    if (peerUserId.isEmpty) return;
    _peerKeyGeneration[peerUserId] = (_peerKeyGeneration[peerUserId] ?? 0) + 1;
    final roomIds = <String>{
      for (final e in _roomKeys.entries)
        if (e.value.peerId == peerUserId) e.key,
      ...?_knownRoomsByPeer[peerUserId],
      for (final e in _roomKeyInflight.entries)
        if (e.value.peerId == peerUserId) e.key,
    };
    for (final rid in roomIds) {
      invalidateRoomKey(rid);
    }
  }

  /// Invalidate semua cache kunci room.
  void invalidateAllRoomKeys() {
    _globalKeyGeneration++;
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
    _isFreshKey = false;
    identityStatusNotifier.value = const OwnIdentityFingerprintStatus(
      status: OwnIdentitySyncStatus.uninitialized,
    );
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
  Future<
    ({String? peerId, bool found, String? peerPubB64, SimpleKeyPair identity})
  >
      _fetchFreshPeerKeyMaterial(String roomId) async {
    final overrideUserId = currentUserIdOverrideForTest;
    final overrideIdentity = identityOverrideForTest;
    if (overrideUserId == null || overrideIdentity == null) {
      if (skipCleanSlateCheckForTest != true &&
          await NewDeviceCleanSlateService.instance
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

    String? peerId;
    try {
      if (resolvePeerIdOverrideForTest != null) {
        final resolved = await resolvePeerIdOverrideForTest!(roomId, userId);
        if (resolved != null && resolved.isNotEmpty) peerId = resolved;
      } else {
        final List<String> activeIds;
        if (listActiveRoomParticipantIdsOverrideForTest != null) {
          activeIds = await listActiveRoomParticipantIdsOverrideForTest!(
            roomId,
            userId,
          );
        } else {
          final rows = await _supabase.client
              .from('room_participants')
              .select('profile_id')
              .eq('room_id', roomId)
              .isFilter('deleted_at', null);
          activeIds = (rows as List)
              .map((r) => (r as Map)['profile_id']?.toString())
              .whereType<String>()
              .toList();
        }
        for (final id in activeIds) {
          if (id != userId) {
            peerId = id;
            break;
          }
        }
        if (peerId == null && activeIds.contains(userId)) {
          String? roomType;
          if (roomTypeOverrideForTest != null) {
            roomType = await roomTypeOverrideForTest!(roomId);
          } else {
            final roomRow = await _supabase.client
                .from('chat_rooms')
                .select('room_type')
                .eq('id', roomId)
                .maybeSingle();
            roomType = roomRow?['room_type'] as String?;
          }
          if (roomType == 'self') {
            peerId = userId;
          }
        }
      }
    } catch (e) {
      if (e is E2eeUnavailableException) rethrow;
      throw E2eeUnavailableException('Gagal memuat data partisipan room', e);
    }
    if (peerId == null || peerId.isEmpty) {
      throw E2eeUnavailableException(
        'Partisipan lawan aktif pada room 1:1 tidak ditemukan.',
      );
    }
    _knownRoomsByPeer.putIfAbsent(peerId, () => <String>{}).add(roomId);
    final activeInflight = _roomKeyInflight[roomId];
    if (activeInflight != null) {
      activeInflight.peerId = peerId;
      activeInflight.peerGen ??= _peerKeyGeneration[peerId] ?? 0;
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

  bool _isRoomGenerationCurrent({
    required String roomId,
    required int startRoomGen,
    required int startGlobalGen,
    String? peerId,
    int? startPeerGen,
  }) {
    if ((_roomKeyGeneration[roomId] ?? 0) != startRoomGen) return false;
    if (_globalKeyGeneration != startGlobalGen) return false;
    if (peerId != null &&
        startPeerGen != null &&
        (_peerKeyGeneration[peerId] ?? 0) != startPeerGen) {
      return false;
    }
    return true;
  }

  Future<SecretKey> _deriveAndCacheRoomKey({
    required String roomId,
    required String peerId,
    required String peerPubB64,
    required SimpleKeyPair identity,
    required int startRoomGen,
    required int startGlobalGen,
    required int startPeerGen,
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
      if (_isRoomGenerationCurrent(
        roomId: roomId,
        startRoomGen: startRoomGen,
        startGlobalGen: startGlobalGen,
        peerId: peerId,
        startPeerGen: startPeerGen,
      )) {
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

  Future<_RoomKeyLookupResult> _roomKeyInternal(
    String roomId, {
    bool forceRefresh = false,
    bool verifyPeerFingerprint = false,
  }) async {
    const maxAttempts = 3;
    var useForceRefresh = forceRefresh;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      final result = await _roomKeyInternalAttempt(
        roomId,
        forceRefresh: useForceRefresh,
        verifyPeerFingerprint: verifyPeerFingerprint,
        canRetryOnInvalidation: attempt < maxAttempts - 1,
      );
      if (result != null) {
        if (verifyPeerFingerprint && !result.fetchedFreshFromServer) {
          useForceRefresh = true;
          continue;
        }
        return result;
      }
      useForceRefresh = true;
    }
    if (verifyPeerFingerprint) {
      throw E2eeUnavailableException(
        'Kunci enkripsi berubah saat mengirim pesan. Silakan coba lagi.',
      );
    }
    return const _RoomKeyLookupResult(key: null, fetchedFreshFromServer: false);
  }

  Future<_RoomKeyLookupResult?> _roomKeyInternalAttempt(
    String roomId, {
    bool forceRefresh = false,
    bool verifyPeerFingerprint = false,
    bool canRetryOnInvalidation = true,
  }) async {
    final now = DateTime.now();
    final currentRoomGen = _roomKeyGeneration[roomId] ?? 0;
    final currentGlobalGen = _globalKeyGeneration;

    if (!forceRefresh && !verifyPeerFingerprint) {
      final cached = _roomKeys[roomId];
      if (cached != null) {
        return _RoomKeyLookupResult(
          key: cached.key,
          peerId: cached.peerId,
          peerFingerprint: cached.peerPublicKeyFingerprint,
          fetchedFreshFromServer: false,
        );
      }
    }

    if (forceRefresh && !verifyPeerFingerprint) {
      final lastRefresh = _lastForceRefreshAt[roomId];
      final inCooldown =
          debugForceRefreshCooldownOverride ??
          (lastRefresh != null && now.difference(lastRefresh) < _rekeyCooldown);
      if (inCooldown) {
        final cached = _roomKeys[roomId];
        if (cached != null) {
          return _RoomKeyLookupResult(
            key: cached.key,
            peerId: cached.peerId,
            peerFingerprint: cached.peerPublicKeyFingerprint,
            fetchedFreshFromServer: false,
          );
        }
      }
    }

    // Single-Flight menghormati generasi room, global, peer, dan freshness
    // untuk SEMUA jalur (dekripsi, forceRefresh, maupun verifyPeerFingerprint).
    final inflight = _roomKeyInflight[roomId];
    if (inflight != null &&
        inflight.roomGen == currentRoomGen &&
        inflight.globalGen == currentGlobalGen &&
        (inflight.peerId == null ||
            (_peerKeyGeneration[inflight.peerId!] ?? 0) == inflight.peerGen) &&
        ((!forceRefresh && !verifyPeerFingerprint) || inflight.isFreshFetch) &&
        (!verifyPeerFingerprint || inflight.isVerifyCaller)) {
      return inflight.completer.future;
    }

    final completer = Completer<_RoomKeyLookupResult?>();
    completer.future.ignore();
    final entry = _InFlightRoomKey(
      roomGen: currentRoomGen,
      globalGen: currentGlobalGen,
      isFreshFetch: true,
      isVerifyCaller: verifyPeerFingerprint,
      completer: completer,
    );
    _roomKeyInflight[roomId] = entry;

    try {
      if (forceRefresh &&
          _isRoomGenerationCurrent(
            roomId: roomId,
            startRoomGen: currentRoomGen,
            startGlobalGen: currentGlobalGen,
          )) {
        _roomKeys.remove(roomId);
        _lastForceRefreshAt[roomId] = now;
      }

      final material = await _fetchFreshPeerKeyMaterial(roomId);
      final peerId = material.peerId;
      final peerPubB64 = material.peerPubB64;
      if (peerId != null && peerId.isNotEmpty) {
        _knownRoomsByPeer.putIfAbsent(peerId, () => <String>{}).add(roomId);
        entry.peerId = peerId;
        entry.peerGen ??= _peerKeyGeneration[peerId] ?? 0;
      }
      final startPeerGen = peerId != null ? (entry.peerGen ?? 0) : 0;

      if (!material.found ||
          peerId == null ||
          peerPubB64 == null ||
          peerPubB64.isEmpty) {
        if (_isRoomGenerationCurrent(
          roomId: roomId,
          startRoomGen: currentRoomGen,
          startGlobalGen: currentGlobalGen,
          peerId: peerId,
          startPeerGen: startPeerGen,
        )) {
          _roomKeys.remove(roomId);
        }
        const res = _RoomKeyLookupResult(
          key: null,
          fetchedFreshFromServer: true,
        );
        completer.complete(res);
        return res;
      }

      final freshFp = getPublicKeyFingerprint(peerPubB64);
      final cached = _roomKeys[roomId];
      if (verifyPeerFingerprint &&
          cached != null &&
          cached.peerId == peerId &&
          cached.peerPublicKeyFingerprint == freshFp &&
          _isRoomGenerationCurrent(
            roomId: roomId,
            startRoomGen: currentRoomGen,
            startGlobalGen: currentGlobalGen,
            peerId: peerId,
            startPeerGen: startPeerGen,
          )) {
        final res = _RoomKeyLookupResult(
          key: cached.key,
          peerId: peerId,
          peerFingerprint: freshFp,
          fetchedFreshFromServer: true,
        );
        completer.complete(res);
        return res;
      }

      final roomKey = await _deriveAndCacheRoomKey(
        roomId: roomId,
        peerId: peerId,
        peerPubB64: peerPubB64,
        identity: material.identity,
        startRoomGen: currentRoomGen,
        startGlobalGen: currentGlobalGen,
        startPeerGen: startPeerGen,
      );

      final genStillCurrent = _isRoomGenerationCurrent(
        roomId: roomId,
        startRoomGen: currentRoomGen,
        startGlobalGen: currentGlobalGen,
        peerId: peerId,
        startPeerGen: startPeerGen,
      );
      if (!genStillCurrent) {
        if (identical(_roomKeyInflight[roomId]?.completer, completer)) {
          _roomKeyInflight.remove(roomId);
        }
        if (canRetryOnInvalidation) {
          completer.complete(null);
          return null;
        }
        if (verifyPeerFingerprint) {
          final err = E2eeUnavailableException(
            'Kunci enkripsi berubah saat mengirim pesan. Silakan coba lagi.',
          );
          completer.completeError(err);
          throw err;
        }
        final res = _RoomKeyLookupResult(
          key: roomKey,
          peerId: peerId,
          peerFingerprint: freshFp,
          fetchedFreshFromServer: false,
        );
        completer.complete(res);
        return res;
      }

      final res = _RoomKeyLookupResult(
        key: roomKey,
        peerId: peerId,
        peerFingerprint: freshFp,
        fetchedFreshFromServer: true,
      );
      completer.complete(res);
      return res;
    } catch (e, st) {
      if (!completer.isCompleted) {
        completer.completeError(e, st);
      }
      rethrow;
    } finally {
      if (identical(_roomKeyInflight[roomId]?.completer, completer)) {
        _roomKeyInflight.remove(roomId);
      }
    }
  }

  Future<SecretKey?> _roomKey(
    String roomId, {
    bool forceRefresh = false,
    bool verifyPeerFingerprint = false,
  }) async => (await _roomKeyInternal(
        roomId,
        forceRefresh: forceRefresh,
        verifyPeerFingerprint: verifyPeerFingerprint,
  )).key;

  Future<E2eeDirectDecryptOutcome> _classifyV1FreshMacFailure({
    bool peerKeyWasFresh = true,
  }) async {
    if (!peerKeyWasFresh) {
      DirectDecryptDiagnosticsLog.record(
        protocol: 'v1',
        reason: DirectDecryptFailureReason.transient,
        isPermanent: false,
      );
      return const E2eeDirectDecryptOutcome(
        content: undecryptableText,
        isUndecryptable: true,
        isPermanentFailure: false,
        reason: DirectDecryptFailureReason.transient,
      );
    }
    if (identityOverrideForTest != null &&
        fetchOwnProfileRowOverrideForTest == null) {
      DirectDecryptDiagnosticsLog.record(
        protocol: 'v1',
        reason: DirectDecryptFailureReason.v1FreshKeyMacMismatch,
        isPermanent: true,
      );
      return const E2eeDirectDecryptOutcome(
        content: undecryptableText,
        isUndecryptable: true,
        isPermanentFailure: true,
        reason: DirectDecryptFailureReason.v1FreshKeyMacMismatch,
      );
    }
    final ownStatus = await inspectOwnIdentityFingerprints(refreshServer: true);
    if (ownStatus.isConflict) {
      DirectDecryptDiagnosticsLog.record(
        protocol: 'v1',
        reason: DirectDecryptFailureReason.v1IdentityConflictBlocked,
        isPermanent: false,
      );
      return const E2eeDirectDecryptOutcome(
        content: undecryptableText,
        isUndecryptable: true,
        isPermanentFailure: false,
        reason: DirectDecryptFailureReason.v1IdentityConflictBlocked,
      );
    }
    if (ownStatus.isStorageError) {
      DirectDecryptDiagnosticsLog.record(
        protocol: 'v1',
        reason: DirectDecryptFailureReason.transient,
        isPermanent: false,
      );
      return const E2eeDirectDecryptOutcome(
        content: undecryptableText,
        isUndecryptable: true,
        isPermanentFailure: false,
        reason: DirectDecryptFailureReason.transient,
      );
    }
    if (ownStatus.isPublishPending) {
      unawaited(retryPendingIdentityPublishIfNeeded());
      DirectDecryptDiagnosticsLog.record(
        protocol: 'v1',
        reason: DirectDecryptFailureReason.v1PublishPendingBlocked,
        isPermanent: false,
      );
      return const E2eeDirectDecryptOutcome(
        content: undecryptableText,
        isUndecryptable: true,
        isPermanentFailure: false,
        reason: DirectDecryptFailureReason.v1PublishPendingBlocked,
      );
    }
    if (ownStatus.errorMessage != null ||
        ownStatus.isUnconfirmed ||
        ownStatus.isServerMissing ||
        !ownStatus.isSynced) {
      final reason = ownStatus.isServerMissing
          ? DirectDecryptFailureReason.v1OrphanedServerPublicKeyDetected
          : DirectDecryptFailureReason.v1IdentityUnconfirmed;
      DirectDecryptDiagnosticsLog.record(
        protocol: 'v1',
        reason: reason,
        isPermanent: false,
      );
      return E2eeDirectDecryptOutcome(
        content: undecryptableText,
        isUndecryptable: true,
        isPermanentFailure: false,
        reason: reason,
      );
    }
    DirectDecryptDiagnosticsLog.record(
      protocol: 'v1',
      reason: DirectDecryptFailureReason.v1FreshKeyMacMismatch,
      isPermanent: true,
    );
    return const E2eeDirectDecryptOutcome(
      content: undecryptableText,
      isUndecryptable: true,
      isPermanentFailure: true,
      reason: DirectDecryptFailureReason.v1FreshKeyMacMismatch,
    );
  }

  // ── Envelope pesan ─────────────────────────────────────────

  /// Enkripsi plaintext untuk room.
  /// - Menjalankan pemeriksaan identitas server vs lokal bila pasca-resume atau
  ///   status belum `synced` (tanpa membuang antrean; pesan ditahan tanpa
  ///   ciphertext bila masih `publishPending` / `unconfirmed` / `conflict` /
  ///   `storageError`).
  /// - Memverifikasi fingerprint kunci publik lawan segar sebelum enkripsi;
  ///   bila berbeda dari cache, kunci room diturunkan ulang dari kunci segar.
  /// - Return null HANYA bila lawan room dipastikan belum punya kunci
  ///   publik (akun lama) — pemanggil boleh mengirim plaintext sebagai
  ///   fallback yang disengaja.
  /// - Melempar [E2eeUnavailableException] bila enkripsi atau fetch kunci
  ///   gagal (fail-closed, tidak pernah pakai kunci lama atau plaintext).
  Future<String?> encryptForRoom(String roomId, String plainText) async {
    if (identityOverrideForTest == null) {
      var st = identityStatusNotifier.value;
      if (_needsPostResumeIdentityCheck ||
          st.status == OwnIdentitySyncStatus.uninitialized ||
          st.isUnconfirmed ||
          st.isServerMissing) {
        st = await reconcileOwnIdentityWithServer();
      } else if (st.isPublishPending) {
        await retryPendingIdentityPublishIfNeeded();
        st = identityStatusNotifier.value;
      }
      if (st.isConflict) {
        throw E2eeIdentityConflictException(
          localFingerprint: st.localFingerprint,
          serverFingerprint: st.serverFingerprint ?? '',
        );
      }
      if (st.isStorageError) {
        throw E2eeStorageReadException(
          st.errorMessage ??
              'Penyimpanan kunci perangkat sementara tidak dapat diakses.',
        );
      }
      if (st.isPublishPending) {
        throw E2eePublishPendingException();
      }
      if (!st.isSynced) {
        throw E2eeIdentityUnconfirmedException();
      }
    }
    final key = await _roomKey(roomId, verifyPeerFingerprint: true);
    if (key == null) return null;
    try {
      final box = await _cipher.encrypt(utf8.encode(plainText), secretKey: key);
      return jsonEncode({
        'v': 1,
        'a': algorithmName,
        'ct': base64Encode(box.concatenation()),
      });
    } catch (e) {
      throw E2eeUnavailableException('Gagal mengenkripsi pesan', e);
    }
  }

  /// Dekripsi envelope 1:1 v1 beserta klasifikasi kegagalan (sementara vs permanen + kode sebab).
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

    if (identityOverrideForTest == null &&
        identityStatusNotifier.value.isConflict) {
      DirectDecryptDiagnosticsLog.record(
        protocol: 'v1',
        reason: DirectDecryptFailureReason.v1IdentityConflictBlocked,
        isPermanent: false,
      );
      return const E2eeDirectDecryptOutcome(
        content: undecryptableText,
        isUndecryptable: true,
        isPermanentFailure: false,
        reason: DirectDecryptFailureReason.v1IdentityConflictBlocked,
      );
    }

    final pass1CachedEntry = _roomKeys[roomId];
    final hadCachedKey = pass1CachedEntry != null;
    final pass1CachedFp = pass1CachedEntry?.peerPublicKeyFingerprint;
    bool pass1FetchedFresh = false;

    // Pass 1: Coba dekripsi dengan kunci saat ini/cached
    try {
      final lookup = await _roomKeyInternal(roomId);
      pass1FetchedFresh = lookup.fetchedFreshFromServer;
      final key = lookup.key;
      if (key == null) {
        DirectDecryptDiagnosticsLog.record(
          protocol: 'v1',
          reason: DirectDecryptFailureReason.transient,
          isPermanent: false,
        );
        return const E2eeDirectDecryptOutcome(
          content: undecryptableText,
          isUndecryptable: true,
          isPermanentFailure: false,
          reason: DirectDecryptFailureReason.transient,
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
        var pass2PeerKeyWasFresh = false;
        try {
          _logger.w(
            'Pass 1 decrypt gagal di room $roomId. Mencoba Auto-Rekeying (Pass 2)...',
          );
          final pass2Lookup = await _roomKeyInternal(
            roomId,
            forceRefresh: true,
          );
          pass2PeerKeyWasFresh = pass2Lookup.fetchedFreshFromServer;
          final freshKey = pass2Lookup.key;
          if (freshKey == null) {
            DirectDecryptDiagnosticsLog.record(
              protocol: 'v1',
              reason: DirectDecryptFailureReason.transient,
              isPermanent: false,
            );
            return const E2eeDirectDecryptOutcome(
              content: undecryptableText,
              isUndecryptable: true,
              isPermanentFailure: false,
              reason: DirectDecryptFailureReason.transient,
            );
          }
          // Jika cooldown force-refresh mengembalikan kunci cache identik tanpa fetch
          // server segar, kegagalan TIDAK boleh diklasifikasi permanen.
          if (!pass2Lookup.fetchedFreshFromServer &&
              pass2Lookup.peerFingerprint == pass1CachedFp) {
            DirectDecryptDiagnosticsLog.record(
              protocol: 'v1',
              reason: DirectDecryptFailureReason.transient,
              isPermanent: false,
            );
            return const E2eeDirectDecryptOutcome(
              content: undecryptableText,
              isUndecryptable: true,
              isPermanentFailure: false,
              reason: DirectDecryptFailureReason.transient,
            );
          }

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
        } catch (e2) {
          final isPass2Crypto =
              e2 is SecretBoxAuthenticationError ||
              e2 is FormatException ||
              e2 is ArgumentError;
          if (isPass2Crypto) {
            return _classifyV1FreshMacFailure(
              peerKeyWasFresh: pass2PeerKeyWasFresh,
            );
          }
          DirectDecryptDiagnosticsLog.record(
            protocol: 'v1',
            reason: DirectDecryptFailureReason.transient,
            isPermanent: false,
          );
          return const E2eeDirectDecryptOutcome(
            content: undecryptableText,
            isUndecryptable: true,
            isPermanentFailure: false,
            reason: DirectDecryptFailureReason.transient,
          );
        }
      }

      if (e is E2eeIdentityConflictException) {
        DirectDecryptDiagnosticsLog.record(
          protocol: 'v1',
          reason: DirectDecryptFailureReason.v1IdentityConflictBlocked,
          isPermanent: false,
        );
        return const E2eeDirectDecryptOutcome(
          content: undecryptableText,
          isUndecryptable: true,
          isPermanentFailure: false,
          reason: DirectDecryptFailureReason.v1IdentityConflictBlocked,
        );
      }
      if (isCryptoOrFormatError && pass1FetchedFresh) {
        return _classifyV1FreshMacFailure();
      }
      if (e is E2eeUnavailableException) {
        _logger.w('decryptForRoom ditunda di room $roomId: ${e.message}');
      } else {
        _logger.e(
          'decryptForRoom error in room $roomId',
          error: e,
          stackTrace: st,
        );
      }
      DirectDecryptDiagnosticsLog.record(
        protocol: 'v1',
        reason: DirectDecryptFailureReason.transient,
        isPermanent: false,
      );
      return const E2eeDirectDecryptOutcome(
        content: undecryptableText,
        isUndecryptable: true,
        isPermanentFailure: false,
        reason: DirectDecryptFailureReason.transient,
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
    final targetLen =
        ((headerAndDataLen + blockSize - 1) ~/ blockSize) * blockSize;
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
    final decrypted = await cipher.decrypt(
      box,
      secretKey: SecretKey(base64Decode(keyB64)),
    );
    final decryptedBytes = decrypted is Uint8List
        ? decrypted
        : Uint8List.fromList(decrypted);

    // Cek apakah berkas memiliki header padding 'MKP1'
    if (decryptedBytes.length >= 8 &&
        decryptedBytes[0] == _paddedMediaMagic[0] &&
        decryptedBytes[1] == _paddedMediaMagic[1] &&
        decryptedBytes[2] == _paddedMediaMagic[2] &&
        decryptedBytes[3] == _paddedMediaMagic[3]) {
      final origLen =
          (decryptedBytes[4] << 24) |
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

  /// Generate sidik jari (Safety Number) dari kunci publik E2EE.
  /// Mengambil hash SHA-256 dari kunci publik lalu memformatnya dalam kelompok 4-karakter hex.
  /// Cocok hanya bila kedua sidik jari non-kosong dan sama persis.
  /// `'' == ''` (kunci kosong/korup di kedua sisi) BUKAN kecocokan (C27).
  static bool publicKeyFingerprintsMatch(String? aB64, String? bB64) {
    if (aB64 == null || aB64.isEmpty || bB64 == null || bB64.isEmpty) {
      return false;
    }
    final a = getPublicKeyFingerprint(aB64);
    final b = getPublicKeyFingerprint(bB64);
    return a.isNotEmpty && b.isNotEmpty && a == b;
  }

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
    if (getPeerPublicKeysOverrideForTest != null) {
      return getPeerPublicKeysOverrideForTest!(otherUserId);
    }
    try {
      final row = await _supabase.client
          .from('public_profiles')
          .select('e2ee_public_key, ed25519_identity_key, e2ee_key_updated_at')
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
