import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../data/repositories/chat_repository.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/group_e2ee_service.dart';
import '../../../data/services/local_message_database.dart';
import '../../../data/services/supabase_service.dart';
import '../../chat/providers/chat_provider.dart';
import '../providers/auth_provider.dart';
import 'session_reset_service.dart';

/// Keputusan durabel per user mengenai evaluasi clean slate perangkat baru (C26 / R10).
enum CleanSlateDecision { completed, notNeeded, freshRegistration }

/// Hasil pembuktian akun baru vs lama saat identitas lokal absen (C26).
enum CleanSlateAccountProof { provenFresh, provenExisting, ambiguous }

/// Status evaluasi pembersihan retroaktif satu kali untuk perangkat kotor lama (C27 / R10).
enum RetroactiveCleanSlateStatus {
  skippedAlreadyDone,
  skippedNotMaster,
  skippedNoDirtyHistory,
  cleaned,
  needsManualChoice,
  failed,
}

@immutable
class RetroactiveCleanSlateResult {
  final RetroactiveCleanSlateStatus status;
  final int clearedRoomCount;
  final int heldRoomCount;
  final DateTime? cutoffUtc;
  final String? reason;

  const RetroactiveCleanSlateResult({
    required this.status,
    this.clearedRoomCount = 0,
    this.heldRoomCount = 0,
    this.cutoffUtc,
    this.reason,
  });

  bool get hasLegalHoldExclusions => heldRoomCount > 0;
}

@immutable
class CleanSlateResult {
  final bool completed;
  final int clearedRoomCount;
  final int heldRoomCount;

  /// Pesan tak terbaca pasca-cutoff / tanpa timestamp yang sengaja
  /// dipertahankan manual cleanup (janji dialog: pesan baru aman).
  final int preservedCount;
  final String? failedAtRoomId;
  final String? errorMessage;

  /// Masih ada pekerjaan di luar batch/cap yang belum dikerjakan
  /// (C29): hasil seperti ini TIDAK boleh ditandai selesai permanen.
  final bool hasMoreRemaining;
  final Set<String> clearedRoomIds;
  final Set<String> heldRoomIds;

  const CleanSlateResult({
    required this.completed,
    this.clearedRoomCount = 0,
    this.heldRoomCount = 0,
    this.preservedCount = 0,
    this.failedAtRoomId,
    this.errorMessage,
    this.hasMoreRemaining = false,
    this.clearedRoomIds = const {},
    this.heldRoomIds = const {},
  });

  bool get hasLegalHoldExclusions => heldRoomCount > 0;
}

/// Port dependensi agar [NewDeviceCleanSlateService] dapat diuji deterministik
/// tanpa terhubung ke Supabase live.
class NewDeviceCleanSlatePorts {
  final Future<List<ResetRoomScope>> Function() fetchAllRoomScopes;
  final Future<DateTime> Function() fetchServerTimeStrict;
  final Future<RoomResetMarkerResult> Function(
    String roomId,
    DateTime resetStartedAtUtc,
  )
  markServerRoomReset;
  final Future<void> Function(String roomId, DateTime cutoffUtc)
      deleteLocalRoomMessagesUpTo;
  final Future<void> Function(String roomId, DateTime cutoffUtc)
      clearLocalRoomCacheSummaryUpTo;
  final Future<void> Function(String roomId, DateTime cutoffUtc)
      deleteLocalRoomCallsUpTo;
  final Future<void> Function(String roomId, DateTime? cutoffUtc)?
      saveLocalRoomHistoryClearedMeta;
  final Future<void> Function() ensureIdentity;
  final Future<SharedPreferences> Function()? prefsProvider;
  final Future<LocalIdentityStorageState> Function()? checkLocalIdentityState;
  final Future<LocalIdentityStorageState> Function()?
      checkLocalEd25519IdentityState;

  const NewDeviceCleanSlatePorts({
    required this.fetchAllRoomScopes,
    required this.fetchServerTimeStrict,
    required this.markServerRoomReset,
    required this.deleteLocalRoomMessagesUpTo,
    required this.clearLocalRoomCacheSummaryUpTo,
    required this.deleteLocalRoomCallsUpTo,
    this.saveLocalRoomHistoryClearedMeta,
    required this.ensureIdentity,
    this.prefsProvider,
    this.checkLocalIdentityState,
    this.checkLocalEd25519IdentityState,
  });
}

/// Layanan clean slate instal ulang / perangkat baru untuk akun lama (Master):
/// menandai `history_cleared_at` lewat RPC idempoten migrasi 163 untuk seluruh
/// room (privat, grup, guardian, vault) sebelum membuat identitas E2EE baru,
/// lalu melakukan sapuan kedua untuk room baru yang muncul selama proses.
class NewDeviceCleanSlateService {
  NewDeviceCleanSlateService._();
  static final NewDeviceCleanSlateService instance =
      NewDeviceCleanSlateService._();

  static final Logger _logger = Logger();

  static const String pendingMarkerPrefix =
      'pending_new_device_clean_slate_v1_';
  static const String decisionMarkerPrefix =
      'new_device_clean_slate_decision_v1_';
  static const String retroactiveDonePrefix =
      'retroactive_clean_slate_done_v1_';
  static const String registrationIntentKey =
      'clean_slate_registration_intent_v1';
  static const String oauthIntentKey = 'clean_slate_oauth_intent_v1';

  /// C26 desain ulang: keputusan + pending adalah SATU record per user
  /// yang ditulis dalam satu `setString` terverifikasi reload. Tidak ada
  /// lagi jendela kill antar-tulis keputusan/pending (mis. keputusan
  /// fresh durabel tetapi pending lama masih hidup lalu mendahului
  /// keputusan pada resume). Kunci v1 lama hanya dibaca sebagai migrasi;
  /// record v2 selalu menang atasnya.
  static const String stateRecordPrefix = 'clean_slate_state_v2_';

  /// Intent hanya membuktikan aliran registrasi/OAuth yang dimulai di
  /// perangkat ini: kedaluwarsa 24 jam, dan akun harus tercipta dalam
  /// jendela aliran itu (bukan kapan pun sesudah intent basi).
  static const Duration intentValidity = Duration(hours: 24);
  static const Duration intentCreationWindow = Duration(minutes: 30);
  static const Duration intentClockSkew = Duration(minutes: 5);

  static String pendingKeyFor(String userId) => '$pendingMarkerPrefix$userId';
  static String decisionKeyFor(String userId) => '$decisionMarkerPrefix$userId';
  static String stateKeyFor(String userId) => '$stateRecordPrefix$userId';
  static String retroactiveDoneKeyFor(String userId) =>
      '$retroactiveDonePrefix$userId';

  final Set<String> _armedUserIds = <String>{};

  /// Serialisasi tulis record state per user dalam proses: tulis
  /// pending basi tidak dapat menghidupkan pending sesudah keputusan.
  final Map<String, Future<bool>> _stateWriteChains = {};

  /// Notifier hasil evaluasi retroaktif satu kali untuk ditampilkan di ChatListScreen
  /// (notice legal-hold singkat tanpa menyebut room, atau pilihan manual berkonsekuensi tertulis).
  final ValueNotifier<RetroactiveCleanSlateResult?> retroactiveNoticeNotifier =
      ValueNotifier<RetroactiveCleanSlateResult?>(null);

  void dismissRetroactiveNotice() {
    retroactiveNoticeNotifier.value = null;
  }

  /// Baca kunci String tanpa melempar saat tipe tersimpan korup:
  /// `typeCorrupt` membedakan "absen" dari "ada tetapi bukan String".
  static ({String? value, bool typeCorrupt}) _prefsStringValue(
    SharedPreferences prefs,
    String key,
  ) {
    final raw = prefs.get(key);
    if (raw == null) return (value: null, typeCorrupt: false);
    if (raw is String) return (value: raw, typeCorrupt: false);
    return (value: null, typeCorrupt: true);
  }

  /// Pulihkan nilai lama apa adanya (termasuk korup tipe) sesudah tulis
  /// state gagal verifikasi, agar kegagalan tidak mengklaim sembuh.
  static Future<void> _restorePrefsValue(
    SharedPreferences prefs,
    String key,
    Object? previous,
  ) async {
    if (previous == null) {
      await prefs.remove(key);
    } else if (previous is String) {
      await prefs.setString(key, previous);
    } else if (previous is bool) {
      await prefs.setBool(key, previous);
    } else if (previous is int) {
      await prefs.setInt(key, previous);
    } else if (previous is double) {
      await prefs.setDouble(key, previous);
    } else if (previous is List) {
      await prefs.setStringList(
        key,
        previous.map((e) => e.toString()).toList(growable: false),
      );
    } else {
      await prefs.remove(key);
    }
  }

  /// Satu record durabel keputusan+pending (C26). Keputusan yang sudah
  /// ada SELALU mengalahkan pending warisan v1: pending tidak pernah
  /// mendahului keputusan fresh/completed/notNeeded.
  ///
  /// Record v2 korup (JSON rusak, bukan map, keputusan tak dikenal,
  /// pending tak terparse, kunci wajib hilang) TIDAK dibaca sebagai
  /// bersih/kosong: jatuh ke warisan v1 bila warisan itu terbaca, dan
  /// bila warisan juga tidak membuktikan apa pun hasilnya
  /// `corruptAmbiguous` — pemanggil wajib mengarahkan ke pilihan
  /// manual / fail-closed, bukan menandai bersih diam-diam (C26).
  Future<
    ({
      CleanSlateDecision? decision,
      DateTime? pendingCutoffUtc,
      bool corruptAmbiguous,
    })
  >
  _readState(
    String userId,
    Future<SharedPreferences> Function()? prefsProvider,
  ) async {
    final prefs = await _getPrefs(prefsProvider);
    // Korup TIPE (bool/int/double/List tersimpan di kunci String) tidak
    // boleh melempar dari getString lalu membuntukan kedua pilihan
    // manual (C26): dibaca sebagai korup ambigu yang dapat diselesaikan
    // keputusan manual eksplisit, bukan error baca permanen.
    final stateRaw = _prefsStringValue(prefs, stateKeyFor(userId));
    final raw = stateRaw.value;
    if (stateRaw.typeCorrupt || (raw != null && raw.isNotEmpty)) {
      final parsed = raw == null ? null : _parseStateRecord(raw);
      if (parsed != null) {
        return (
          decision: parsed.decision,
          pendingCutoffUtc: parsed.pendingCutoffUtc,
          corruptAmbiguous: false,
        );
      }
      // Korup: coba warisan v1 sebelum menyatakan ambigu.
      final legacy = _readLegacyState(prefs, userId);
      if (legacy.decision != null || legacy.pendingCutoffUtc != null) {
        return (
          decision: legacy.decision,
          pendingCutoffUtc: legacy.pendingCutoffUtc,
          corruptAmbiguous: false,
        );
      }
      return (decision: null, pendingCutoffUtc: null, corruptAmbiguous: true);
    }
    final legacy = _readLegacyState(prefs, userId);
    return (
      decision: legacy.decision,
      pendingCutoffUtc: legacy.pendingCutoffUtc,
      // Warisan v1 yang ada tetapi korup juga ambigu, bukan kosong.
      corruptAmbiguous: legacy.corrupt,
    );
  }

  /// Parse ketat record v2; null = korup (bukan kosong sah). Record
  /// kosong sah hanya `{"decision":null,"pending_cutoff":null}` persis
  /// seperti yang ditulis [_writeStateLocked].
  ({CleanSlateDecision? decision, DateTime? pendingCutoffUtc})?
  _parseStateRecord(String raw) {
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    if (!decoded.containsKey('decision') ||
        !decoded.containsKey('pending_cutoff')) {
      return null;
    }
    final decisionRaw = decoded['decision'];
    CleanSlateDecision? decision;
    if (decisionRaw != null) {
      for (final d in CleanSlateDecision.values) {
        if (d.name == decisionRaw) decision = d;
      }
      if (decision == null) return null;
    }
    final pendingRaw = decoded['pending_cutoff'];
    DateTime? pending;
    if (pendingRaw != null) {
      if (pendingRaw is! String) return null;
      pending = DateTime.tryParse(pendingRaw)?.toUtc();
      if (pending == null) return null;
    }
    // Keputusan menang atas pending yang ikut tertulis (sembuhkan saat
    // tulis berikutnya); keduanya sah secara bentuk.
    return (
      decision: decision,
      pendingCutoffUtc: decision != null ? null : pending,
    );
  }

  ({CleanSlateDecision? decision, DateTime? pendingCutoffUtc, bool corrupt})
  _readLegacyState(SharedPreferences prefs, String userId) {
    var corrupt = false;
    CleanSlateDecision? legacyDecision;
    final legacyValue = _prefsStringValue(prefs, decisionKeyFor(userId));
    if (legacyValue.typeCorrupt) corrupt = true;
    final legacyRaw = legacyValue.value;
    if (legacyRaw != null && legacyRaw.isNotEmpty) {
      for (final d in CleanSlateDecision.values) {
        if (d.name == legacyRaw) legacyDecision = d;
      }
      if (legacyDecision == null) corrupt = true;
    }
    DateTime? legacyPending;
    if (legacyDecision == null) {
      final pendingValue = _prefsStringValue(prefs, pendingKeyFor(userId));
      if (pendingValue.typeCorrupt) corrupt = true;
      final pendingRaw = pendingValue.value;
      if (pendingRaw != null && pendingRaw.isNotEmpty) {
        try {
          final decoded = jsonDecode(pendingRaw);
          if (decoded is Map && decoded['reset_started_at'] is String) {
            legacyPending = DateTime.tryParse(
              decoded['reset_started_at'] as String,
            )?.toUtc();
          }
        } catch (_) {
          legacyPending = null;
        }
        if (legacyPending == null) corrupt = true;
      }
    }
    return (
      decision: legacyDecision,
      pendingCutoffUtc: legacyPending,
      corrupt: corrupt && legacyDecision == null && legacyPending == null,
    );
  }

  /// True bila record state korup dan warisan v1 tidak membuktikan
  /// keputusan/pending apa pun (C26): wajib pilihan manual, dilarang
  /// ditandai bersih/notNeeded diam-diam. Error baca = true
  /// (fail-closed).
  Future<bool> hasCorruptAmbiguousState(
    String userId, {
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    if (userId.isEmpty) return true;
    try {
      return (await _readState(userId, prefsProvider)).corruptAmbiguous;
    } catch (_) {
      return true;
    }
  }

  /// Menulis record state dalam SATU transaksi kunci tunggal +
  /// verifikasi reload baca-balik persis. Gagal = nilai lama dipulihkan
  /// agar cache tidak mengklaim state yang tidak durabel.
  Future<bool> _writeState({
    required String userId,
    required CleanSlateDecision? decision,
    required DateTime? pendingCutoffUtc,
    Future<SharedPreferences> Function()? prefsProvider,
  }) {
    if (userId.isEmpty) return Future<bool>.value(false);
    final previous = _stateWriteChains[userId] ?? Future<bool>.value(true);
    final next = previous.then(
      (_) => _writeStateLocked(
        userId: userId,
        decision: decision,
        pendingCutoffUtc: pendingCutoffUtc,
        prefsProvider: prefsProvider,
      ),
    );
    _stateWriteChains[userId] = next;
    return next;
  }

  Future<bool> _writeStateLocked({
    required String userId,
    required CleanSlateDecision? decision,
    required DateTime? pendingCutoffUtc,
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    try {
      // Baca ulang di dalam seksi terserialisasi: pending tidak boleh
      // menimpa keputusan, dan clearPending tidak boleh menghapus
      // keputusan yang baru saja ditulis jalur lain.
      final current = await _readState(userId, prefsProvider);
      if (decision == null && pendingCutoffUtc == null) {
        // Tulis kosong (clearPending) tidak boleh menghapus keputusan
        // maupun menyembuhkan record korup jadi bersih diam-diam.
        if (current.corruptAmbiguous) return false;
        decision = current.decision;
      }
      // C26: pending TIDAK PERNAH menimpa keputusan yang sudah ada,
      // dan cutoff pending yang sudah durabel tidak digeser tulis
      // berikutnya (kill/ack tidak menggeser cutoff). Siklus baru
      // hanya lahir dari record tanpa keputusan (mis. instal ulang).
      if (decision == null && pendingCutoffUtc != null) {
        if (current.decision != null) return false;
        final existingPending = current.pendingCutoffUtc;
        if (existingPending != null) {
          return existingPending.isAtSameMomentAs(pendingCutoffUtc);
        }
      }
      // Keputusan berbeda tidak saling menimpa diam-diam; keputusan
      // sama idempoten. `notNeeded` juga tidak boleh menimpa record
      // korup ambigu — itu bersih diam-diam, wajib pilihan manual.
      // Keputusan eksplisit lain (fresh manual / completed sesudah
      // eksekusi) adalah resolusi manual yang sah atas record korup.
      if (decision != null) {
        if (current.decision != null && current.decision != decision) {
          return false;
        }
        if (current.corruptAmbiguous &&
            decision == CleanSlateDecision.notNeeded) {
          return false;
        }
        // `notNeeded` otomatis juga tidak menghapus pending yang
        // sedang hidup; fresh manual/completed adalah resolusi
        // eksplisit atas pending itu.
        if (decision == CleanSlateDecision.notNeeded &&
            current.pendingCutoffUtc != null) {
          return false;
        }
      }
      final prefs = await _getPrefs(prefsProvider);
      // Nilai lama bisa korup tipe; keputusan manual eksplisit
      // menimpanya dengan record String sah (resolusi C26), kegagalan
      // verifikasi memulihkannya apa adanya.
      final previousRaw = prefs.get(stateKeyFor(userId));
      final payload = jsonEncode({
        'decision': decision?.name,
        'pending_cutoff': decision != null
            ? null
            : pendingCutoffUtc?.toUtc().toIso8601String(),
      });
      final ok = await prefs.setString(stateKeyFor(userId), payload);
      await prefs.reload();
      if (!ok || prefs.getString(stateKeyFor(userId)) != payload) {
        try {
          await _restorePrefsValue(prefs, stateKeyFor(userId), previousRaw);
          await prefs.reload();
        } catch (_) {}
        return false;
      }
      // Best-effort buang kunci v1; kegagalannya tidak berbahaya karena
      // record v2 selalu menang saat dibaca.
      try {
        await prefs.remove(decisionKeyFor(userId));
        await prefs.remove(pendingKeyFor(userId));
      } catch (_) {}
      return true;
    } catch (e) {
      _logger.w('Gagal menulis state clean slate untuk $userId: $e');
      return false;
    }
  }

  Future<CleanSlateDecision?> readDecision(
    String userId, {
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    if (userId.isEmpty) return null;
    try {
      return (await _readState(userId, prefsProvider)).decision;
    } catch (e) {
      _logger.w('Gagal membaca keputusan clean slate untuk $userId: $e');
      return null;
    }
  }

  /// Keputusan + penghapusan pending dalam satu tulis atomik (C26):
  /// kill kapan pun tidak menyisakan pending yang menghidupkan ulang
  /// clean slate untuk akun yang sudah diputuskan.
  Future<bool> writeDecision({
    required String userId,
    required CleanSlateDecision decision,
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    final ok = await _writeState(
      userId: userId,
      decision: decision,
      pendingCutoffUtc: null,
      prefsProvider: prefsProvider,
    );
    if (ok) _armedUserIds.remove(userId);
    return ok;
  }

  Future<bool> isRetroactiveDone(
    String userId, {
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    if (userId.isEmpty) return false;
    try {
      final prefs = await _getPrefs(prefsProvider);
      return prefs.getBool(retroactiveDoneKeyFor(userId)) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> markRetroactiveDone(
    String userId, {
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    if (userId.isEmpty) return false;
    try {
      final prefs = await _getPrefs(prefsProvider);
      final ok = await prefs.setBool(retroactiveDoneKeyFor(userId), true);
      if (!ok) return false;
      await prefs.reload();
      return prefs.getBool(retroactiveDoneKeyFor(userId)) == true;
    } catch (_) {
      return false;
    }
  }

  // ── Intent registrasi/OAuth: menutup jendela kill sesudah signUp ──
  // Intent ditulis durabel SEBELUM signUp/redirect, kedaluwarsa 24 jam,
  // terikat ke user pertama yang membuktikannya, dan hanya membuktikan
  // fresh bila akun tercipta dalam jendela aliran itu. Intent basi /
  // milik user lain / skew jam tidak pernah jadi fresh palsu (C26):
  // sisanya ambigu -> pilihan manual, bukan bersih diam-diam.

  static String _emailHash(String email) =>
      crypto.sha256.convert(utf8.encode(email.trim().toLowerCase())).toString();

  Future<bool> _writeIntent(
    String key, {
    String? emailHash,
    DateTime? startedAtUtc,
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    try {
      final prefs = await _getPrefs(prefsProvider);
      final started = (startedAtUtc ?? DateTime.now().toUtc()).toUtc();
      final payload = jsonEncode({
        'email_hash': ?emailHash,
        'started_at': started.toIso8601String(),
        'expires_at': started.add(intentValidity).toIso8601String(),
        'bound_user_id': null,
      });
      final ok = await prefs.setString(key, payload);
      if (!ok) return false;
      await prefs.reload();
      return prefs.getString(key) == payload;
    } catch (_) {
      return false;
    }
  }

  Future<bool> writeRegistrationIntent(
    String email, {
    DateTime? startedAtUtc,
    Future<SharedPreferences> Function()? prefsProvider,
  }) {
    if (email.trim().isEmpty) return Future<bool>.value(false);
    return _writeIntent(
      registrationIntentKey,
      emailHash: _emailHash(email),
      startedAtUtc: startedAtUtc,
      prefsProvider: prefsProvider,
    );
  }

  Future<bool> writeOAuthIntent({
    DateTime? startedAtUtc,
    Future<SharedPreferences> Function()? prefsProvider,
  }) => _writeIntent(
    oauthIntentKey,
    startedAtUtc: startedAtUtc,
    prefsProvider: prefsProvider,
  );

  Future<void> clearRegistrationIntent({
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    try {
      final prefs = await _getPrefs(prefsProvider);
      await prefs.remove(registrationIntentKey);
    } catch (_) {}
  }

  Future<void> clearOAuthIntent({
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    try {
      final prefs = await _getPrefs(prefsProvider);
      await prefs.remove(oauthIntentKey);
    } catch (_) {}
  }

  Future<
    ({
      String? emailHash,
      DateTime? startedAtUtc,
      DateTime? expiresAtUtc,
      String? boundUserId,
    })?
  >
  _readIntent(
    String key,
    Future<SharedPreferences> Function()? prefsProvider,
  ) async {
    try {
      final prefs = await _getPrefs(prefsProvider);
      final raw = prefs.getString(key);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      DateTime? parse(Object? v) =>
          v is String ? DateTime.tryParse(v)?.toUtc() : null;
      final started = parse(decoded['started_at']);
      return (
        emailHash: decoded['email_hash'] as String?,
        startedAtUtc: started,
        // Intent warisan tanpa expires_at tetap kedaluwarsa dari started.
        expiresAtUtc:
            parse(decoded['expires_at']) ??
            started?.add(intentValidity),
        boundUserId: decoded['bound_user_id'] as String?,
      );
    } catch (_) {
      return null;
    }
  }

  /// Mengikat intent ke user yang membuktikannya agar intent yang sama
  /// tidak dapat dipakai user lain (fresh palsu lintas akun).
  Future<bool> _bindIntent(
    String key,
    String userId,
    Future<SharedPreferences> Function()? prefsProvider,
  ) async {
    try {
      final prefs = await _getPrefs(prefsProvider);
      final raw = prefs.getString(key);
      if (raw == null || raw.isEmpty) return false;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return false;
      if (decoded['bound_user_id'] == userId) return true;
      if (decoded['bound_user_id'] != null) return false;
      decoded['bound_user_id'] = userId;
      final payload = jsonEncode(decoded);
      final ok = await prefs.setString(key, payload);
      if (!ok) return false;
      await prefs.reload();
      return prefs.getString(key) == payload;
    } catch (_) {
      return false;
    }
  }

  /// Membuktikan fresh/lama/ambigu untuk identitas absen tanpa keputusan.
  /// Kunci server / login perangkat baru adalah bukti lama. Intent hanya
  /// bukti fresh bila: belum kedaluwarsa, tidak terikat user lain, dan
  /// akun tercipta dalam [started-skew, started+jendela aliran]. Akun
  /// tercipta jauh sebelum intent = lama; dekat sebelum intent (skew jam
  /// perangkat vs server tak terbukti) atau jauh sesudah jendela = ambigu.
  Future<CleanSlateAccountProof> proveAccountFreshness({
    required String userId,
    required String? email,
    required DateTime? accountCreatedAtUtc,
    required bool hasUsername,
    required bool hasServerKeys,
    required bool newDeviceLogin,
    DateTime? nowUtc,
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    if (hasServerKeys || newDeviceLogin) {
      return CleanSlateAccountProof.provenExisting;
    }
    final now = (nowUtc ?? DateTime.now().toUtc()).toUtc();
    final created = accountCreatedAtUtc?.toUtc();

    Future<CleanSlateAccountProof?> evaluateIntent(
      String key, {
      required bool emailMatches,
    }) async {
      final intent = await _readIntent(key, prefsProvider);
      if (intent == null || !emailMatches) return null;
      final started = intent.startedAtUtc;
      final expires = intent.expiresAtUtc;
      if (started == null || expires == null || now.isAfter(expires)) {
        // Intent kedaluwarsa dibersihkan, tidak membuktikan apa pun.
        try {
          final prefs = await _getPrefs(prefsProvider);
          await prefs.remove(key);
        } catch (_) {}
        return null;
      }
      if (intent.boundUserId != null && intent.boundUserId != userId) {
        return null;
      }
      if (created == null) return CleanSlateAccountProof.ambiguous;
      if (created.isBefore(started.subtract(intentValidity))) {
        return CleanSlateAccountProof.provenExisting;
      }
      if (created.isBefore(started.subtract(intentClockSkew)) ||
          created.isAfter(started.add(intentCreationWindow))) {
        return CleanSlateAccountProof.ambiguous;
      }
      // Terbukti aliran ini: ikat ke user sebelum mengklaim fresh.
      if (!await _bindIntent(key, userId, prefsProvider)) {
        return CleanSlateAccountProof.ambiguous;
      }
      return CleanSlateAccountProof.provenFresh;
    }

    final regProof = await evaluateIntent(
      registrationIntentKey,
      emailMatches:
          email != null &&
          email.trim().isNotEmpty &&
          (await _readIntent(
                registrationIntentKey,
                prefsProvider,
              ))?.emailHash ==
              _emailHash(email),
    );
    if (regProof != null) return regProof;
    final oauthProof = await evaluateIntent(
      oauthIntentKey,
      emailMatches: true,
    );
    if (oauthProof != null) return oauthProof;
    if (hasUsername) return CleanSlateAccountProof.provenExisting;
    return CleanSlateAccountProof.ambiguous;
  }

  /// Membuat pending cutoff durabel SEBELUM ack onboarding tampil selesai
  /// (C26): kill sebelum ack tidak menggeser cutoff. Mengembalikan cutoff
  /// lama bila pending sudah ada; null bila gagal (fail-closed, coba lagi).
  Future<DateTime?> ensurePendingCutoff({
    required String userId,
    required Future<DateTime> Function() fetchServerTimeStrict,
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    if (userId.isEmpty) return null;
    // Keputusan durabel mengalahkan pending: jangan buat pending baru
    // untuk akun yang sudah diputuskan (C26).
    try {
      final state = await _readState(userId, prefsProvider);
      if (state.decision != null) return null;
      // Record korup ambigu: jangan buat pending otomatis menimpa
      // bukti yang rusak; onboarding mengarahkan ke pilihan manual.
      if (state.corruptAmbiguous) return null;
      if (state.pendingCutoffUtc != null) {
        markOnboardingArmed(userId);
        return state.pendingCutoffUtc;
      }
    } catch (_) {
      return null;
    }
    markOnboardingArmed(userId);
    final existing = await readPendingCleanSlate(
      userId,
      prefsProvider: prefsProvider,
    );
    if (existing != null) return existing;
    final DateTime serverNow;
    try {
      serverNow = (await fetchServerTimeStrict()).toUtc();
    } catch (_) {
      return null;
    }
    final saved = await writePendingCleanSlate(
      userId: userId,
      resetStartedAtUtc: serverNow,
      prefsProvider: prefsProvider,
    );
    if (!saved) return null;
    final readBack = await readPendingCleanSlate(
      userId,
      prefsProvider: prefsProvider,
    );
    return readBack;
  }

  /// Menahan jalur latar pembuatan identitas sejak onboarding terdeteksi
  /// (bahkan sebelum pengguna menekan tombol "Saya Mengerti, Lanjutkan").
  void markOnboardingArmed(String userId) {
    if (userId.isEmpty) return;
    _armedUserIds.add(userId);
  }

  void clearOnboardingArmed(String userId) {
    _armedUserIds.remove(userId);
  }

  bool isOnboardingArmed(String userId) => _armedUserIds.contains(userId);

  Future<SharedPreferences> _getPrefs(
    Future<SharedPreferences> Function()? prefsProvider,
  ) => (prefsProvider ?? SharedPreferences.getInstance)();

  /// Pending hanya hidup bila belum ada keputusan; keputusan durabel
  /// selalu mengalahkan pending warisan (C26).
  Future<DateTime?> readPendingCleanSlate(
    String userId, {
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    if (userId.isEmpty) return null;
    try {
      return (await _readState(userId, prefsProvider)).pendingCutoffUtc;
    } catch (e) {
      _logger.w('Gagal membaca pending clean slate untuk $userId: $e');
      return null;
    }
  }

  Future<bool> hasPendingCleanSlate(
    String userId, {
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    return (await readPendingCleanSlate(
          userId,
          prefsProvider: prefsProvider,
        )) !=
        null;
  }

  /// Pending ditulis ke record state yang sama secara atomik: record
  /// tidak pernah memuat keputusan+pending sekaligus. Menolak (false)
  /// bila keputusan sudah ada atau cutoff pending lain sudah durabel
  /// — pending tidak menimpa keputusan/cutoff (C26).
  Future<bool> writePendingCleanSlate({
    required String userId,
    required DateTime resetStartedAtUtc,
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    return _writeState(
      userId: userId,
      decision: null,
      pendingCutoffUtc: resetStartedAtUtc,
      prefsProvider: prefsProvider,
    );
  }

  /// Menghapus pending dalam record yang sama, terverifikasi reload;
  /// hasilnya wajib dihormati pemanggil (false = pending masih hidup).
  /// Keputusan yang sudah ada dipertahankan apa adanya.
  Future<bool> clearPendingCleanSlate({
    required String userId,
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    try {
      final state = await _readState(userId, prefsProvider);
      // Pending tak diketahui karena record korup: jangan klaim
      // sudah terhapus.
      if (state.corruptAmbiguous) return false;
      if (state.pendingCutoffUtc == null) {
        // Sudah tidak ada pending efektif; sembuhkan warisan v1 bila
        // keputusan ada agar tidak bangkit lagi.
        if (state.decision != null) {
          return await _writeState(
            userId: userId,
            decision: state.decision,
            pendingCutoffUtc: null,
            prefsProvider: prefsProvider,
          );
        }
        return true;
      }
      return await _writeState(
        userId: userId,
        decision: state.decision,
        pendingCutoffUtc: null,
        prefsProvider: prefsProvider,
      );
    } catch (e) {
      _logger.w('Gagal menghapus pending clean slate untuk $userId: $e');
      return false;
    }
  }

  /// True bila jalur latar (realtime, room status, protocol v2, grup Ed25519)
  /// harus melewatkan pembuatan identitas baru (C27 / C28 / R10):
  /// 1. Armed atau pending marker ada => `true`.
  /// 2. Keputusan durabel (`completed`, `notNeeded`, `freshRegistration`) => `false`.
  /// 3. Belum dievaluasi => cek identitas lokal X25519 & Ed25519; bila salah satu
  ///    `provenAbsent` atau `error` => `true` (fail-closed, cegah balapan).
  Future<bool> shouldSkipBackgroundIdentityInit(
    String? userId, {
    Future<SharedPreferences> Function()? prefsProvider,
    Future<LocalIdentityStorageState> Function()? checkLocalIdentityState,
    Future<LocalIdentityStorageState> Function()?
    checkLocalEd25519IdentityState,
  }) async {
    if (userId == null || userId.isEmpty) return false;
    if (_armedUserIds.contains(userId)) return true;
    // Keputusan durabel menang atas pending warisan (C26): akun
    // fresh/completed tidak ditahan pending lama. Armed eksplisit di
    // memori tetap menahan; writeDecision membersihkannya.
    try {
      final state = await _readState(userId, prefsProvider);
      if (state.decision != null) return false;
      if (state.pendingCutoffUtc != null) return true;
      // Record korup ambigu menahan identitas latar sampai pilihan
      // manual, walau identitas lokal tampak ada (C26).
      if (state.corruptAmbiguous) return true;
    } catch (_) {
      return true;
    }

    final xChecker =
        checkLocalIdentityState ??
        () => E2eeService.instance.checkLocalIdentityState(userId: userId);
    final edChecker =
        checkLocalEd25519IdentityState ??
        () => GroupE2eeService.instance.checkLocalEd25519IdentityState(
              userId: userId,
            );
    try {
      final xState = await xChecker();
      if (xState != LocalIdentityStorageState.present) return true;
      final edState = await edChecker();
      if (edState != LocalIdentityStorageState.present) return true;
      return false;
    } catch (_) {
      return true;
    }
  }

  /// Menjalankan clean slate untuk sesi Master aktif.
  Future<CleanSlateResult> executeForActiveMaster(WidgetRef ref) async {
    final authState = ref.read(authProvider);
    if (authState.isGuestActive) {
      return const CleanSlateResult(
        completed: false,
        errorMessage: 'Clean slate tidak dijalankan pada sesi kedua.',
      );
    }
    final userId = authState.user?.id ?? SupabaseService().currentUserId;
    if (userId == null || userId.isEmpty) {
      return const CleanSlateResult(
        completed: false,
        errorMessage: 'Pengguna belum masuk.',
      );
    }

    final authRepo = ref.read(authRepositoryProvider);
    final chatRepo = ref.read(chatRepositoryProvider);

    final ports = NewDeviceCleanSlatePorts(
      fetchAllRoomScopes: () async {
        final rows = await chatRepo.fetchAllUserRoomScopes();
        return rows
            .map(
              (r) => ResetRoomScope(
                roomId: r.roomId,
                isGroup: r.isGroup,
                otherUserId: r.otherUserId,
              ),
            )
            .toList(growable: false);
      },
      fetchServerTimeStrict: authRepo.getServerTimeStrict,
      markServerRoomReset: (roomId, resetStartedAtUtc) async {
        // Cutoff pending tetap persis: RPC cutoff, bukan reset yang
        // memasang waktu server saat penandaan (kill/ack tak menggeser).
        final res = await chatRepo.markRoomHistoryClearedAtCutoff(
          roomId,
          resetStartedAtUtc,
        );
        if (res.isHeld) {
          return const RoomResetMarkerResult.held();
        }
        return RoomResetMarkerResult.cleared(res.clearedAtUtc!);
      },
      deleteLocalRoomMessagesUpTo:
          LocalMessageDatabase.instance.deleteRoomMessagesUpTo,
      clearLocalRoomCacheSummaryUpTo:
          LocalMessageDatabase.instance.clearRoomCacheSummaryUpTo,
      deleteLocalRoomCallsUpTo:
          LocalMessageDatabase.instance.deleteRoomCallsUpTo,
      saveLocalRoomHistoryClearedMeta:
          LocalMessageDatabase.instance.saveRoomHistoryClearedMeta,
      ensureIdentity: () => E2eeService.instance.ensureIdentity(
            allowDuringPendingCleanSlate: true,
          ),
      checkLocalIdentityState: () =>
          E2eeService.instance.checkLocalIdentityState(userId: userId),
      checkLocalEd25519IdentityState: () => GroupE2eeService.instance
          .checkLocalEd25519IdentityState(userId: userId),
    );

    final result = await execute(userId: userId, ports: ports);
    if (result.completed) {
      ChatRepository.clearAllSessionCaches();
    }
    return result;
  }

  /// Eksekusi inti 6 langkah dengan urutan ketat dan fail-closed.
  Future<CleanSlateResult> execute({
    required String userId,
    required NewDeviceCleanSlatePorts ports,
  }) async {
    if (userId.isEmpty) {
      return const CleanSlateResult(
        completed: false,
        errorMessage: 'ID pengguna tidak valid.',
      );
    }

    // Keputusan durabel yang sudah ada tidak ditimpa eksekusi baru
    // (C26): pending baru akan ditolak gerbang tulis, jadi gagal
    // jujur di sini sebelum menyentuh server/riwayat. Record korup
    // ambigu boleh dilanjutkan hanya lewat eksekusi eksplisit ini
    // (pilihan manual pengguna), bukan jalur otomatis.
    final existingDecision = await readDecision(
      userId,
      prefsProvider: ports.prefsProvider,
    );
    if (existingDecision != null) {
      return const CleanSlateResult(
        completed: false,
        errorMessage:
            'Status perangkat ini sudah diputuskan sebelumnya sehingga pembersihan riwayat dibatalkan.',
      );
    }

    // 0. Gerbang tri-state X25519 & Ed25519 sebelum menyentuh server/riwayat lokal:
    //    error baca storage TIDAK BOLEH memicu clean-slate destruktif maupun
    //    melepas status armed (agar jalur latar tidak membuat identitas baru).
    if (ports.checkLocalEd25519IdentityState != null) {
      final edState = await ports.checkLocalEd25519IdentityState!();
      if (edState == LocalIdentityStorageState.error) {
        return const CleanSlateResult(
          completed: false,
          errorMessage:
              'Penyimpanan kunci perangkat sementara tidak dapat diakses. Riwayat tidak dihapus — coba lagi.',
        );
      }
    }
    if (ports.checkLocalIdentityState != null) {
      final storageState = await ports.checkLocalIdentityState!();
      if (storageState == LocalIdentityStorageState.error) {
        return const CleanSlateResult(
          completed: false,
          errorMessage:
              'Penyimpanan kunci perangkat sementara tidak dapat diakses. Riwayat tidak dihapus — coba lagi.',
        );
      }
      final existingPending = await readPendingCleanSlate(
        userId,
        prefsProvider: ports.prefsProvider,
      );
      // Record korup ambigu + identitas ada adalah pilihan manual
      // "bersihkan" pengguna (C26): eksekusi eksplisit ini resolusinya,
      // bukan kebuntuan. Tanpa korup/pending, identitas ada tetap batal.
      final corruptAmbiguous = await hasCorruptAmbiguousState(
        userId,
        prefsProvider: ports.prefsProvider,
      );
      if (storageState == LocalIdentityStorageState.present &&
          existingPending == null &&
          !corruptAmbiguous) {
        clearOnboardingArmed(userId);
        return const CleanSlateResult(
          completed: false,
          errorMessage:
              'Identitas perangkat sudah tersedia sehingga pembersihan riwayat dibatalkan.',
        );
      }
    }

    markOnboardingArmed(userId);

    // 1. Ambil atau buat pending marker dengan waktu server ketat.
    DateTime? resetStartedAtUtc = await readPendingCleanSlate(
      userId,
      prefsProvider: ports.prefsProvider,
    );
    if (resetStartedAtUtc == null) {
      try {
        resetStartedAtUtc = (await ports.fetchServerTimeStrict()).toUtc();
      } catch (e) {
        _logger.w('Gagal mengambil waktu server untuk clean slate: $e');
        return const CleanSlateResult(
          completed: false,
          errorMessage:
              'Gagal terhubung ke server untuk menyiapkan perangkat baru. Periksa koneksi Anda lalu coba lagi.',
        );
      }

      final saved = await writePendingCleanSlate(
        userId: userId,
        resetStartedAtUtc: resetStartedAtUtc,
        prefsProvider: ports.prefsProvider,
      );
      if (!saved) {
        return const CleanSlateResult(
          completed: false,
          errorMessage:
              'Gagal menyiapkan status perangkat baru di penyimpanan lokal. Coba lagi.',
        );
      }
    }

    final processedRoomIds = <String>{};
    var clearedCount = 0;
    var heldCount = 0;

    Future<CleanSlateResult?> markAndPurgeScopes(
      List<ResetRoomScope> scopes,
    ) async {
      for (final scope in scopes) {
        if (scope.roomId.isEmpty || !processedRoomIds.add(scope.roomId)) {
          continue;
        }
        try {
          final marker = await ports.markServerRoomReset(
            scope.roomId,
            resetStartedAtUtc!,
          );
          if (marker.isHeld) {
            heldCount++;
            continue;
          }
          final cutoff = marker.clearedAtUtc;
          if (cutoff == null) {
            return CleanSlateResult(
              completed: false,
              clearedRoomCount: clearedCount,
              heldRoomCount: heldCount,
              failedAtRoomId: scope.roomId,
              errorMessage:
                  'Waktu penanda riwayat dari server tidak valid. Coba lagi.',
            );
          }
          await ports.deleteLocalRoomMessagesUpTo(scope.roomId, cutoff);
          await ports.clearLocalRoomCacheSummaryUpTo(scope.roomId, cutoff);
          await ports.deleteLocalRoomCallsUpTo(scope.roomId, cutoff);
          if (ports.saveLocalRoomHistoryClearedMeta != null) {
            await ports.saveLocalRoomHistoryClearedMeta!(scope.roomId, cutoff);
          }
          clearedCount++;
        } catch (e) {
          _logger.w('Gagal menandai clean slate room ${scope.roomId}: $e');
          return CleanSlateResult(
            completed: false,
            clearedRoomCount: clearedCount,
            heldRoomCount: heldCount,
            failedAtRoomId: scope.roomId,
            errorMessage:
                'Gagal membersihkan riwayat ruang pada perangkat baru. Periksa koneksi Anda lalu coba lagi.',
          );
        }
      }
      return null;
    }

    // 2 & 3. Sapuan pertama: semua room yang sudah ada sebelum identitas dibuat.
    List<ResetRoomScope> firstScopes;
    try {
      firstScopes = await ports.fetchAllRoomScopes();
    } catch (e) {
      _logger.w('Gagal memuat daftar room clean slate (sapuan 1): $e');
      return const CleanSlateResult(
        completed: false,
        errorMessage:
            'Gagal memuat daftar obrolan untuk penyiapan perangkat baru. Periksa koneksi Anda lalu coba lagi.',
      );
    }

    final firstFailure = await markAndPurgeScopes(firstScopes);
    if (firstFailure != null) {
      return firstFailure;
    }

    // 4. Buat & terbitkan identitas lokal baru (idempoten bila sudah ada saat resume).
    try {
      await ports.ensureIdentity();
    } catch (e) {
      _logger.w('Gagal menyiapkan identitas lokal saat clean slate: $e');
      return CleanSlateResult(
        completed: false,
        clearedRoomCount: clearedCount,
        heldRoomCount: heldCount,
        errorMessage:
            'Gagal menyiapkan kunci keamanan perangkat. Periksa koneksi Anda lalu coba lagi.',
      );
    }

    // 5. Sapuan kedua: tangkap room yang baru muncul di antara sapuan 1 dan identitas.
    List<ResetRoomScope> secondScopes;
    try {
      secondScopes = await ports.fetchAllRoomScopes();
    } catch (e) {
      _logger.w('Gagal memuat daftar room clean slate (sapuan 2): $e');
      return CleanSlateResult(
        completed: false,
        clearedRoomCount: clearedCount,
        heldRoomCount: heldCount,
        errorMessage:
            'Gagal memverifikasi daftar obrolan terbaru. Periksa koneksi Anda lalu coba lagi.',
      );
    }

    final secondFailure = await markAndPurgeScopes(secondScopes);
    if (secondFailure != null) {
      return secondFailure;
    }

    // 6. Keputusan completed + penghapusan pending adalah SATU tulis
    //    record terverifikasi (C26): tidak ada jendela kill di antaranya.
    //    Gagal = belum selesai, pending lama utuh untuk resume cutoff sama.
    final decisionDurable = await writeDecision(
      userId: userId,
      decision: CleanSlateDecision.completed,
      prefsProvider: ports.prefsProvider,
    );
    if (!decisionDurable) {
      return CleanSlateResult(
        completed: false,
        clearedRoomCount: clearedCount,
        heldRoomCount: heldCount,
        errorMessage:
            'Status penyiapan perangkat baru belum tersimpan di perangkat. Coba lagi.',
      );
    }
    clearOnboardingArmed(userId);
    // Room held belum bersih: jangan tandai retroaktif selesai permanen
    // agar sesudah penahanan lepas evaluasi berjalan lagi (C29).
    if (heldCount == 0) {
      await markRetroactiveDone(userId, prefsProvider: ports.prefsProvider);
    }

    return CleanSlateResult(
      completed: true,
      clearedRoomCount: clearedCount,
      heldRoomCount: heldCount,
    );
  }

  /// Evaluasi retroaktif satu kali untuk perangkat kotor lama (C27 / R10 / Adendum 1).
  /// HANYA membersihkan diam-diam bila seluruh 5 syarat bukti terpenuhi:
  ///   1. Belum pernah selesai & sesi Master.
  ///   2. Sidik jari X25519 + Ed25519 lokal cocok persis dengan server.
  ///   3. `e2ee_key_updated_at` tersedia dan `<= serverNow`.
  ///   4. Tidak ada pesan lokal terbaca (non-sentinel) bertimestamp `<= cutoff`.
  ///   5. Ada riwayat pra-cutoff / tak terbaca yang memang kotor.
  /// Bila tidak terbukti => NOL pembersihan diam-diam (`needsManualChoice`).
  Future<RetroactiveCleanSlateResult> evaluateAndRunRetroactiveCleanSlate({
    required String userId,
    required bool isMasterSession,
    required DateTime? serverKeyUpdatedAtUtc,
    required DateTime serverNowUtc,
    required bool localFingerprintsMatchServer,
    required int readableNonSentinelCountAtOrBeforeCutoff,
    required bool hasDirtyPreCutoffHistory,

    /// Probe server riwayat terenkripsi pra-cutoff (C27): sentinel yang
    /// hanya ada di server (belum terunduh lokal) tetap terdeteksi.
    /// `true` = ada, `false` = terbukti tidak ada, `null` = belum
    /// terdeteksi tuntas -> DILARANG menandai selesai permanen.
    required bool? hasServerPreCutoffEncryptedHistory,
    bool dirtyDetectionUnknown = false,
    required Future<List<ResetRoomScope>> Function() fetchAllRoomScopes,
    required Future<RoomResetMarkerResult> Function(
      String roomId,
      DateTime cutoffUtc,
    )
    markServerRoomAtCutoff,
    required Future<void> Function(String roomId, DateTime cutoffUtc)
        deleteLocalRoomMessagesUpTo,
    required Future<void> Function(String roomId, DateTime cutoffUtc)
        clearLocalRoomCacheSummaryUpTo,
    required Future<void> Function(String roomId, DateTime cutoffUtc)
        deleteLocalRoomCallsUpTo,
    Future<void> Function(String roomId, DateTime? cutoffUtc)?
        saveLocalRoomHistoryClearedMeta,
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    if (!isMasterSession || userId.isEmpty) {
      return const RetroactiveCleanSlateResult(
        status: RetroactiveCleanSlateStatus.skippedNotMaster,
      );
    }
    if (await isRetroactiveDone(userId, prefsProvider: prefsProvider)) {
      return const RetroactiveCleanSlateResult(
        status: RetroactiveCleanSlateStatus.skippedAlreadyDone,
      );
    }
    if (dirtyDetectionUnknown) {
      // Error baca deteksi kotor: JANGAN tandai selesai permanen (C27).
      return const RetroactiveCleanSlateResult(
        status: RetroactiveCleanSlateStatus.failed,
        reason: 'Riwayat lama belum dapat diperiksa; akan dicoba lagi.',
      );
    }
    // Sentinel server-saja: lokal bersih bukan bukti bersih. Probe
    // belum tuntas / cutoff tak diketahui = belum terdeteksi, jangan
    // tandai selesai permanen (C27).
    final dirty =
        hasDirtyPreCutoffHistory ||
        hasServerPreCutoffEncryptedHistory == true;
    if (!dirty &&
        (hasServerPreCutoffEncryptedHistory == null ||
            serverKeyUpdatedAtUtc == null)) {
      return const RetroactiveCleanSlateResult(
        status: RetroactiveCleanSlateStatus.failed,
        reason:
            'Riwayat lama di server belum dapat diperiksa; akan dicoba lagi.',
      );
    }
    if (!dirty) {
      final marked = await markRetroactiveDone(
        userId,
        prefsProvider: prefsProvider,
      );
      if (!marked) {
        return const RetroactiveCleanSlateResult(
          status: RetroactiveCleanSlateStatus.failed,
          reason:
              'Status pemeriksaan riwayat belum tersimpan; akan dicoba lagi.',
        );
      }
      return const RetroactiveCleanSlateResult(
        status: RetroactiveCleanSlateStatus.skippedNoDirtyHistory,
      );
    }

    final cutoffUtc = serverKeyUpdatedAtUtc?.toUtc();
    final nowUtc = serverNowUtc.toUtc();
    final proven =
        localFingerprintsMatchServer &&
        cutoffUtc != null &&
        !cutoffUtc.isAfter(nowUtc) &&
        readableNonSentinelCountAtOrBeforeCutoff == 0;

    if (!proven) {
      return RetroactiveCleanSlateResult(
        status: RetroactiveCleanSlateStatus.needsManualChoice,
        cutoffUtc: cutoffUtc,
        reason:
            'Batas waktu identitas perangkat ini belum dapat dibuktikan secara otomatis. '
            'Riwayat obrolan Anda tidak dihapus. Anda dapat memilih pembersihan manual bila diperlukan.',
      );
    }

    List<ResetRoomScope> scopes;
    try {
      scopes = await fetchAllRoomScopes();
    } catch (_) {
      return const RetroactiveCleanSlateResult(
        status: RetroactiveCleanSlateStatus.failed,
        reason: 'Gagal memuat daftar obrolan untuk pembersihan retroaktif.',
      );
    }

    var clearedCount = 0;
    var heldCount = 0;
    for (final scope in scopes) {
      if (scope.roomId.isEmpty) continue;
      try {
        final marker = await markServerRoomAtCutoff(scope.roomId, cutoffUtc);
        if (marker.isHeld) {
          heldCount++;
          continue;
        }
        final effectiveCutoff = marker.clearedAtUtc ?? cutoffUtc;
        await deleteLocalRoomMessagesUpTo(scope.roomId, effectiveCutoff);
        await clearLocalRoomCacheSummaryUpTo(scope.roomId, effectiveCutoff);
        await deleteLocalRoomCallsUpTo(scope.roomId, effectiveCutoff);
        if (saveLocalRoomHistoryClearedMeta != null) {
          await saveLocalRoomHistoryClearedMeta(scope.roomId, effectiveCutoff);
        }
        clearedCount++;
      } catch (_) {
        return RetroactiveCleanSlateResult(
          status: RetroactiveCleanSlateStatus.failed,
          clearedRoomCount: clearedCount,
          heldRoomCount: heldCount,
          cutoffUtc: cutoffUtc,
          reason: 'Gagal menandai batas riwayat pada salah satu ruang.',
        );
      }
    }

    // Room held belum bersih: jangan tandai selesai permanen agar
    // evaluasi berjalan lagi sesudah penahanan lepas (C29). Room lain
    // yang sudah ditandai idempoten pada pengulangan.
    if (heldCount == 0) {
      final markedDone = await markRetroactiveDone(
        userId,
        prefsProvider: prefsProvider,
      );
      if (!markedDone) {
        return RetroactiveCleanSlateResult(
          status: RetroactiveCleanSlateStatus.failed,
          clearedRoomCount: clearedCount,
          heldRoomCount: heldCount,
          cutoffUtc: cutoffUtc,
          reason: 'Status pembersihan belum tersimpan; akan dicoba lagi.',
        );
      }
    }
    ChatRepository.clearAllSessionCaches();

    return RetroactiveCleanSlateResult(
      status: RetroactiveCleanSlateStatus.cleaned,
      clearedRoomCount: clearedCount,
      heldRoomCount: heldCount,
      cutoffUtc: cutoffUtc,
    );
  }

  /// Pemanggil produksi evaluasi retroaktif satu kali untuk sesi Master aktif (C27 / C29 / R10).
  Future<RetroactiveCleanSlateResult> runRetroactiveCheckForActiveMaster(
    WidgetRef ref,
  ) async {
    final authState = ref.read(authProvider);
    if (authState.isGuestActive || LocalMessageDatabase.instance.isDecoy) {
      return const RetroactiveCleanSlateResult(
        status: RetroactiveCleanSlateStatus.skippedNotMaster,
      );
    }
    final userId = authState.user?.id ?? SupabaseService().currentUserId;
    if (userId == null || userId.isEmpty) {
      return const RetroactiveCleanSlateResult(
        status: RetroactiveCleanSlateStatus.skippedNotMaster,
      );
    }
    if (await isRetroactiveDone(userId)) {
      return const RetroactiveCleanSlateResult(
        status: RetroactiveCleanSlateStatus.skippedAlreadyDone,
      );
    }

    final authRepo = ref.read(authRepositoryProvider);
    final chatRepo = ref.read(chatRepositoryProvider);
    try {
      final profile = await authRepo.getProfile(allowCacheFallback: false);
      if (profile == null) {
        return const RetroactiveCleanSlateResult(
          status: RetroactiveCleanSlateStatus.failed,
        );
      }
      final xState = await E2eeService.instance.checkLocalIdentityState(
        userId: userId,
      );
      final edState = await GroupE2eeService.instance
          .checkLocalEd25519IdentityState(userId: userId);
      final serverX = profile.e2eePublicKey;
      final serverEd = profile.ed25519IdentityKey;
      String? localX;
      String? localEd;
      if (xState == LocalIdentityStorageState.present &&
          edState == LocalIdentityStorageState.present) {
        localX = await E2eeService.instance.readExistingLocalPublicKeyB64(
          userId: userId,
        );
        final edBytes = await GroupE2eeService.instance.getIdentityPublicKey(
          userId: userId,
        );
        localEd = base64Encode(edBytes);
      }
      final fingerprintsMatch =
          E2eeService.publicKeyFingerprintsMatch(serverX, localX) &&
          E2eeService.publicKeyFingerprintsMatch(serverEd, localEd);

      final serverNowUtc = await authRepo.getServerTimeStrict();
      final cutoffUtc = profile.e2eeKeyUpdatedAt?.toUtc();
      final detection = await LocalMessageDatabase.instance
          .detectDirtyPreCutoffHistory(cutoffUtc);
      final hasDirty = detection == DirtyHistoryDetection.dirty;
      final readableCount = cutoffUtc != null
          ? await LocalMessageDatabase.instance
              .countReadableNonSentinelMessagesUpTo(cutoffUtc)
          : 1;
      // C27: sentinel server-saja (belum terunduh lokal) wajib ikut
      // terdeteksi sebelum evaluasi boleh ditandai selesai permanen.
      final serverProbe = cutoffUtc == null
          ? null
          : await chatRepo.probeServerPreCutoffEncryptedHistory(cutoffUtc);

      final result = await evaluateAndRunRetroactiveCleanSlate(
        userId: userId,
        isMasterSession: true,
        serverKeyUpdatedAtUtc: cutoffUtc,
        serverNowUtc: serverNowUtc,
        localFingerprintsMatchServer: fingerprintsMatch,
        readableNonSentinelCountAtOrBeforeCutoff: readableCount,
        hasDirtyPreCutoffHistory: hasDirty,
        hasServerPreCutoffEncryptedHistory: serverProbe,
        dirtyDetectionUnknown: detection == DirtyHistoryDetection.unknown,
        fetchAllRoomScopes: () async {
          final rows = await chatRepo.fetchAllUserRoomScopes();
          return rows
              .map(
                (r) => ResetRoomScope(
                  roomId: r.roomId,
                  isGroup: r.isGroup,
                  otherUserId: r.otherUserId,
                ),
              )
              .toList(growable: false);
        },
        markServerRoomAtCutoff: (roomId, cutoff) async {
          final res = await chatRepo.markRoomHistoryClearedAtCutoff(
            roomId,
            cutoff,
          );
          if (res.isHeld) {
            return const RoomResetMarkerResult.held();
          }
          return RoomResetMarkerResult.cleared(res.clearedAtUtc!);
        },
        deleteLocalRoomMessagesUpTo:
            LocalMessageDatabase.instance.deleteRoomMessagesUpTo,
        clearLocalRoomCacheSummaryUpTo:
            LocalMessageDatabase.instance.clearRoomCacheSummaryUpTo,
        deleteLocalRoomCallsUpTo:
            LocalMessageDatabase.instance.deleteRoomCallsUpTo,
        saveLocalRoomHistoryClearedMeta:
            LocalMessageDatabase.instance.saveRoomHistoryClearedMeta,
      );

      if (result.status == RetroactiveCleanSlateStatus.cleaned) {
        try {
          unawaited(
            ref
                .read(chatRoomsProvider.notifier)
                .reloadFromLocalCache(syncRemoteInBackground: true),
          );
        } catch (_) {}
        if (result.hasLegalHoldExclusions) {
          retroactiveNoticeNotifier.value = result;
        }
      } else if (result.status ==
          RetroactiveCleanSlateStatus.needsManualChoice) {
        retroactiveNoticeNotifier.value = result;
      }
      return result;
    } catch (e) {
      _logger.w('Evaluasi retroaktif clean slate gagal: $e');
      return const RetroactiveCleanSlateResult(
        status: RetroactiveCleanSlateStatus.failed,
      );
    }
  }

  /// Inti pembersihan manual C29: HANYA pesan tak terbaca pra-cutoff
  /// yang disembunyikan per-pesan; sentinel jujur pasca-cutoff dan
  /// pesan tanpa timestamp terbukti selamat, riwayat terbaca tidak
  /// pernah disentuh, room legal-hold dilewati. Sesuai janji dialog:
  /// "riwayat lama yang tidak terbaca disembunyikan, pesan baru aman".
  /// Cap satu batch pembersihan manual (C29). Mencapai cap berarti
  /// pekerjaan dilanjutkan batch berikutnya, bukan selesai permanen.
  static const int manualCleanupBatchLimit = 5000;

  Future<CleanSlateResult> executeManualUnreadableCleanup({
    required DateTime cutoffUtc,
    bool mayHaveMoreBeyondBatch = false,
    required List<({String id, String roomId, DateTime? createdAt})>
    unreadableRefs,
    required Future<bool> Function(String roomId) isRoomHeld,
    required Future<void> Function(String messageId, String roomId)
    hideMessageStrict,
    required Future<void> Function(List<String> ids) deleteLocalByIds,
    required Future<void> Function(String roomId) clearUnreadableSummaryPreview,
  }) async {
    final cutoff = cutoffUtc.toUtc();
    final byRoom = <String, List<String>>{};
    var preserved = 0;
    for (final ref in unreadableRefs) {
      final created = ref.createdAt?.toUtc();
      if (created == null || created.isAfter(cutoff)) {
        preserved++;
        continue;
      }
      byRoom.putIfAbsent(ref.roomId, () => []).add(ref.id);
    }
    final clearedRoomIds = <String>{};
    final heldRoomIds = <String>{};
    for (final entry in byRoom.entries) {
      final held = await isRoomHeld(entry.key);
      if (held) {
        heldRoomIds.add(entry.key);
        continue;
      }
      for (final id in entry.value) {
        await hideMessageStrict(id, entry.key);
      }
      await deleteLocalByIds(entry.value);
      await clearUnreadableSummaryPreview(entry.key);
      clearedRoomIds.add(entry.key);
    }
    return CleanSlateResult(
      // Batch tepat cap belum membuktikan habis: belum selesai.
      completed: !mayHaveMoreBeyondBatch,
      clearedRoomCount: clearedRoomIds.length,
      heldRoomCount: heldRoomIds.length,
      preservedCount: preserved,
      hasMoreRemaining: mayHaveMoreBeyondBatch,
      clearedRoomIds: clearedRoomIds,
      heldRoomIds: heldRoomIds,
      errorMessage: mayHaveMoreBeyondBatch
          ? 'Masih ada riwayat lama yang belum dibersihkan. Coba lagi untuk melanjutkan.'
          : null,
    );
  }

  /// Pembersihan manual ber-batch sampai daftar tak terbaca pra-cutoff
  /// terbukti habis (C29): batch tepat [batchLimit] selalu dilanjutkan
  /// pengambilan berikutnya. Berhenti belum-selesai (tanpa menandai
  /// permanen) bila batch yang sama berulang tanpa kemajuan, mis.
  /// seluruhnya room legal-hold yang memang tidak boleh disentuh.
  Future<CleanSlateResult> executeManualCleanupBatches({
    required DateTime cutoffUtc,
    required Future<List<({String id, String roomId, DateTime? createdAt})>>
    Function(int limit)
    fetchBatch,
    required Future<bool> Function(String roomId) isRoomHeld,
    required Future<void> Function(String messageId, String roomId)
    hideMessageStrict,
    required Future<void> Function(List<String> ids) deleteLocalByIds,
    required Future<void> Function(String roomId) clearUnreadableSummaryPreview,
    int batchLimit = manualCleanupBatchLimit,
  }) async {
    final clearedRoomIds = <String>{};
    final heldRoomIds = <String>{};
    var preserved = 0;
    Set<String>? previousBatchIds;
    while (true) {
      final refs = await fetchBatch(batchLimit);
      if (refs.isEmpty) {
        return CleanSlateResult(
          completed: true,
          clearedRoomCount: clearedRoomIds.length,
          heldRoomCount: heldRoomIds.length,
          preservedCount: preserved,
          clearedRoomIds: clearedRoomIds,
          heldRoomIds: heldRoomIds,
        );
      }
      final batchIds = refs.map((r) => r.id).toSet();
      if (previousBatchIds != null &&
          batchIds.length == previousBatchIds.length &&
          batchIds.containsAll(previousBatchIds)) {
        // Batch identik sesudah dikerjakan = tanpa kemajuan (held /
        // dipertahankan). Jujur belum selesai, jangan loop selamanya
        // dan jangan tandai selesai permanen.
        return CleanSlateResult(
          completed: false,
          clearedRoomCount: clearedRoomIds.length,
          heldRoomCount: heldRoomIds.length,
          preservedCount: preserved,
          hasMoreRemaining: true,
          clearedRoomIds: clearedRoomIds,
          heldRoomIds: heldRoomIds,
          errorMessage:
              'Sebagian riwayat lama belum dapat dibersihkan. Coba lagi nanti untuk melanjutkan.',
        );
      }
      previousBatchIds = batchIds;
      final mayHaveMore = refs.length >= batchLimit;
      final batch = await executeManualUnreadableCleanup(
        cutoffUtc: cutoffUtc,
        mayHaveMoreBeyondBatch: mayHaveMore,
        unreadableRefs: refs,
        isRoomHeld: isRoomHeld,
        hideMessageStrict: hideMessageStrict,
        deleteLocalByIds: deleteLocalByIds,
        clearUnreadableSummaryPreview: clearUnreadableSummaryPreview,
      );
      clearedRoomIds.addAll(batch.clearedRoomIds);
      heldRoomIds.addAll(batch.heldRoomIds);
      preserved += batch.preservedCount;
      if (!mayHaveMore) {
        return CleanSlateResult(
          completed: true,
          clearedRoomCount: clearedRoomIds.length,
          heldRoomCount: heldRoomIds.length,
          preservedCount: preserved,
          clearedRoomIds: clearedRoomIds,
          heldRoomIds: heldRoomIds,
        );
      }
      // Tepat cap: lanjutkan batch berikutnya, bukan selesai.
    }
  }

  /// Pembersihan manual LENGKAP (C29): batch lokal saja tidak pernah
  /// cukup untuk selesai permanen — sentinel pra-cutoff yang hanya ada
  /// di server (belum terunduh lokal) wajib ikut disembunyikan dan
  /// diverifikasi ulang kosong. Probe server gagal / sentinel tetap
  /// muncul / room held = belum selesai (`hasMoreRemaining`), pemanggil
  /// dilarang menandai retroaktif selesai permanen.
  Future<CleanSlateResult> executeManualCleanupComplete({
    required DateTime cutoffUtc,
    required Future<List<({String id, String roomId, DateTime? createdAt})>>
    Function(int limit)
    fetchLocalBatch,
    required Future<List<({String id, String roomId, DateTime? createdAt})>>
    Function()
    fetchServerUnreadableRefs,
    required Future<bool> Function(String roomId) isRoomHeld,
    required Future<void> Function(String messageId, String roomId)
    hideMessageStrict,
    required Future<void> Function(List<String> ids) deleteLocalByIds,
    required Future<void> Function(String roomId) clearUnreadableSummaryPreview,
    int batchLimit = manualCleanupBatchLimit,
  }) async {
    final cutoff = cutoffUtc.toUtc();
    bool actionable(({String id, String roomId, DateTime? createdAt}) ref) {
      final created = ref.createdAt?.toUtc();
      return created != null && !created.isAfter(cutoff);
    }

    CleanSlateResult merge(
      CleanSlateResult a,
      CleanSlateResult? b, {
      required bool completed,
      String? errorMessage,
    }) {
      final cleared = {...a.clearedRoomIds, ...?b?.clearedRoomIds};
      final held = {...a.heldRoomIds, ...?b?.heldRoomIds};
      return CleanSlateResult(
        completed: completed,
        clearedRoomCount: cleared.length,
        heldRoomCount: held.length,
        preservedCount: a.preservedCount + (b?.preservedCount ?? 0),
        hasMoreRemaining: !completed,
        clearedRoomIds: cleared,
        heldRoomIds: held,
        errorMessage: errorMessage,
      );
    }

    final local = await executeManualCleanupBatches(
      cutoffUtc: cutoff,
      fetchBatch: fetchLocalBatch,
      isRoomHeld: isRoomHeld,
      hideMessageStrict: hideMessageStrict,
      deleteLocalByIds: deleteLocalByIds,
      clearUnreadableSummaryPreview: clearUnreadableSummaryPreview,
      batchLimit: batchLimit,
    );
    if (!local.completed) return local;

    final List<({String id, String roomId, DateTime? createdAt})> serverRefs;
    try {
      serverRefs = (await fetchServerUnreadableRefs())
          .where(actionable)
          .toList(growable: false);
    } catch (_) {
      return merge(
        local,
        null,
        completed: false,
        errorMessage:
            'Riwayat lama di server belum dapat diperiksa. Coba lagi untuk melanjutkan.',
      );
    }
    if (serverRefs.isEmpty) {
      return merge(local, null, completed: true);
    }

    final remaining = [...serverRefs];
    final server = await executeManualCleanupBatches(
      cutoffUtc: cutoff,
      fetchBatch: (limit) async => remaining.take(limit).toList(),
      isRoomHeld: isRoomHeld,
      hideMessageStrict: (id, roomId) async {
        await hideMessageStrict(id, roomId);
        remaining.removeWhere((r) => r.id == id);
      },
      deleteLocalByIds: deleteLocalByIds,
      clearUnreadableSummaryPreview: clearUnreadableSummaryPreview,
      batchLimit: batchLimit,
    );
    if (!server.completed) {
      return merge(
        local,
        server,
        completed: false,
        errorMessage: server.errorMessage,
      );
    }

    // Verifikasi ulang: hide yang tidak diakui server / sentinel
    // pra-cutoff yang baru tiba tidak boleh ditandai selesai permanen.
    try {
      final verify = (await fetchServerUnreadableRefs()).where(actionable);
      if (verify.isNotEmpty) {
        return merge(
          local,
          server,
          completed: false,
          errorMessage:
              'Masih ada riwayat lama di server yang belum dibersihkan. Coba lagi untuk melanjutkan.',
        );
      }
    } catch (_) {
      return merge(
        local,
        server,
        completed: false,
        errorMessage:
            'Riwayat lama di server belum dapat diverifikasi. Coba lagi untuk melanjutkan.',
      );
    }
    return merge(local, server, completed: true);
  }

  /// Pembersihan manual eksplisit oleh pengguna ketika cutoff otomatis tidak
  /// dapat dibuktikan (C29 / R10). Terikat cutoff yang sama dengan janji
  /// dialog (`e2ee_key_updated_at`, dijepit ke waktu server): sentinel
  /// pasca-cutoff selamat. Cutoff tak diketahui = gagal jujur, nol
  /// penyembunyian, tidak ditandai selesai. Room held juga tidak
  /// ditandai selesai permanen.
  Future<CleanSlateResult> executeManualRetroactiveCleanupForActiveMaster(
    WidgetRef ref,
  ) async {
    final authState = ref.read(authProvider);
    final userId = authState.user?.id ?? SupabaseService().currentUserId;
    if (authState.isGuestActive ||
        LocalMessageDatabase.instance.isDecoy ||
        userId == null ||
        userId.isEmpty) {
      return const CleanSlateResult(
        completed: false,
        errorMessage: 'Pembersihan manual hanya tersedia pada sesi utama.',
      );
    }

    final chatRepo = ref.read(chatRepositoryProvider);
    final authRepo = ref.read(authRepositoryProvider);
    try {
      var cutoffUtc = retroactiveNoticeNotifier.value?.cutoffUtc?.toUtc();
      if (cutoffUtc == null) {
        final profile = await authRepo.getProfile(allowCacheFallback: false);
        cutoffUtc = profile?.e2eeKeyUpdatedAt?.toUtc();
      }
      if (cutoffUtc == null) {
        return const CleanSlateResult(
          completed: false,
          errorMessage:
              'Batas waktu riwayat lama belum dapat dibuktikan, jadi tidak ada pesan yang disembunyikan. Coba lagi nanti.',
        );
      }
      final serverNowUtc = await authRepo.getServerTimeStrict();
      if (cutoffUtc.isAfter(serverNowUtc)) {
        cutoffUtc = serverNowUtc;
      }
      final effectiveCutoff = cutoffUtc;
      // C29: lokal + sentinel server + verifikasi ulang sebelum
      // boleh ditandai selesai permanen di bawah.
      final result = await executeManualCleanupComplete(
        cutoffUtc: effectiveCutoff,
        fetchLocalBatch: (limit) => LocalMessageDatabase.instance
            .listUnreadableLocalMessages(
              cutoffUtc: effectiveCutoff,
              limit: limit,
            ),
        fetchServerUnreadableRefs: () =>
            chatRepo.listServerPreCutoffEncryptedMessageRefs(effectiveCutoff),
        isRoomHeld: (roomId) async {
          // Probe legal-hold lewat RPC cutoff epoch: held tidak menulis
          // apa pun; tidak held hanya memasang penanda epoch (tanpa pesan
          // yang tersembunyi oleh penanda itu sendiri).
          final res = await chatRepo.markRoomHistoryClearedAtCutoff(
            roomId,
            DateTime.utc(1970),
          );
          return res.isHeld;
        },
        hideMessageStrict: (messageId, roomId) =>
            chatRepo.hideMessageForMeStrict(messageId, roomId: roomId),
        deleteLocalByIds:
            LocalMessageDatabase.instance.deleteLocalMessagesByIds,
        clearUnreadableSummaryPreview: (roomId) => LocalMessageDatabase
            .instance
            .clearUnreadableRoomSummaryPreview(
              roomId,
              cutoffUtc: effectiveCutoff,
            ),
      );
      // Cap/batch belum habis atau room held: TIDAK ditandai selesai
      // permanen dan notice dipertahankan agar dapat dilanjutkan.
      // Probe terakhir tepat sebelum penandaan permanen (C29):
      // sentinel server yang tiba di tengah proses menahan penandaan.
      if (result.completed && result.heldRoomCount == 0) {
        final probe = await chatRepo.probeServerPreCutoffEncryptedHistory(
          effectiveCutoff,
        );
        if (probe != false) {
          return CleanSlateResult(
            completed: false,
            clearedRoomCount: result.clearedRoomCount,
            heldRoomCount: result.heldRoomCount,
            preservedCount: result.preservedCount,
            hasMoreRemaining: true,
            clearedRoomIds: result.clearedRoomIds,
            heldRoomIds: result.heldRoomIds,
            errorMessage:
                'Masih ada riwayat lama di server yang belum dibersihkan. Coba lagi untuk melanjutkan.',
          );
        }
        final marked = await markRetroactiveDone(userId);
        if (!marked) {
          return const CleanSlateResult(
            completed: false,
            errorMessage:
                'Riwayat tak terbaca sudah disembunyikan, tetapi statusnya belum tersimpan. Coba lagi.',
          );
        }
      }
      if (result.completed && result.heldRoomCount == 0) {
        dismissRetroactiveNotice();
      }
      ChatRepository.clearAllSessionCaches();
      try {
        unawaited(
          ref
              .read(chatRoomsProvider.notifier)
              .reloadFromLocalCache(syncRemoteInBackground: true),
        );
      } catch (_) {}
      return result;
    } catch (e) {
      _logger.w('Pembersihan manual retroaktif gagal: $e');
      return const CleanSlateResult(
        completed: false,
        errorMessage:
            'Gagal membersihkan riwayat lama. Periksa koneksi Anda lalu coba lagi.',
      );
    }
  }
}
