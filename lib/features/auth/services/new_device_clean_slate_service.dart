import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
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
enum CleanSlateDecision {
  completed,
  notNeeded,
  freshRegistration,
}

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
  final String? failedAtRoomId;
  final String? errorMessage;

  const CleanSlateResult({
    required this.completed,
    this.clearedRoomCount = 0,
    this.heldRoomCount = 0,
    this.failedAtRoomId,
    this.errorMessage,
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
  ) markServerRoomReset;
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

  static const String pendingMarkerPrefix = 'pending_new_device_clean_slate_v1_';
  static const String decisionMarkerPrefix = 'new_device_clean_slate_decision_v1_';
  static const String retroactiveDonePrefix = 'retroactive_clean_slate_done_v1_';

  static String pendingKeyFor(String userId) => '$pendingMarkerPrefix$userId';
  static String decisionKeyFor(String userId) => '$decisionMarkerPrefix$userId';
  static String retroactiveDoneKeyFor(String userId) => '$retroactiveDonePrefix$userId';

  final Set<String> _armedUserIds = <String>{};

  /// Notifier hasil evaluasi retroaktif satu kali untuk ditampilkan di ChatListScreen
  /// (notice legal-hold singkat tanpa menyebut room, atau pilihan manual berkonsekuensi tertulis).
  final ValueNotifier<RetroactiveCleanSlateResult?> retroactiveNoticeNotifier =
      ValueNotifier<RetroactiveCleanSlateResult?>(null);

  void dismissRetroactiveNotice() {
    retroactiveNoticeNotifier.value = null;
  }

  Future<CleanSlateDecision?> readDecision(
    String userId, {
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    if (userId.isEmpty) return null;
    try {
      final prefs = await _getPrefs(prefsProvider);
      final raw = prefs.getString(decisionKeyFor(userId));
      if (raw == null || raw.isEmpty) return null;
      for (final d in CleanSlateDecision.values) {
        if (d.name == raw) return d;
      }
      return null;
    } catch (e) {
      _logger.w('Gagal membaca keputusan clean slate untuk $userId: $e');
      return null;
    }
  }

  Future<bool> writeDecision({
    required String userId,
    required CleanSlateDecision decision,
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    if (userId.isEmpty) return false;
    try {
      final prefs = await _getPrefs(prefsProvider);
      final ok = await prefs.setString(decisionKeyFor(userId), decision.name);
      if (ok && decision != CleanSlateDecision.completed) {
        _armedUserIds.remove(userId);
      }
      return ok;
    } catch (e) {
      _logger.w('Gagal menulis keputusan clean slate untuk $userId: $e');
      return false;
    }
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

  Future<void> markRetroactiveDone(
    String userId, {
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    if (userId.isEmpty) return;
    try {
      final prefs = await _getPrefs(prefsProvider);
      await prefs.setBool(retroactiveDoneKeyFor(userId), true);
    } catch (_) {}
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
  ) =>
      (prefsProvider ?? SharedPreferences.getInstance)();

  Future<DateTime?> readPendingCleanSlate(
    String userId, {
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    if (userId.isEmpty) return null;
    try {
      final prefs = await _getPrefs(prefsProvider);
      final raw = prefs.getString(pendingKeyFor(userId));
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final tsRaw = decoded['reset_started_at'];
      if (tsRaw is! String || tsRaw.isEmpty) return null;
      return DateTime.tryParse(tsRaw)?.toUtc();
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

  Future<bool> writePendingCleanSlate({
    required String userId,
    required DateTime resetStartedAtUtc,
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    try {
      final prefs = await _getPrefs(prefsProvider);
      final payload = jsonEncode({
        'reset_started_at': resetStartedAtUtc.toUtc().toIso8601String(),
      });
      return await prefs.setString(pendingKeyFor(userId), payload);
    } catch (e) {
      _logger.w('Gagal menulis pending clean slate untuk $userId: $e');
      return false;
    }
  }

  Future<bool> clearPendingCleanSlate({
    required String userId,
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    try {
      final prefs = await _getPrefs(prefsProvider);
      return await prefs.remove(pendingKeyFor(userId));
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
    Future<LocalIdentityStorageState> Function()? checkLocalEd25519IdentityState,
  }) async {
    if (userId == null || userId.isEmpty) return false;
    if (_armedUserIds.contains(userId)) return true;
    if (await hasPendingCleanSlate(userId, prefsProvider: prefsProvider)) {
      return true;
    }
    final decision = await readDecision(userId, prefsProvider: prefsProvider);
    if (decision != null) return false;

    final xChecker = checkLocalIdentityState ??
        () => E2eeService.instance.checkLocalIdentityState(userId: userId);
    final edChecker = checkLocalEd25519IdentityState ??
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
        final res = await chatRepo.markRoomHistoryClearedForReset(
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
      ensureIdentity: () =>
          E2eeService.instance.ensureIdentity(
            allowDuringPendingCleanSlate: true,
          ),
      checkLocalIdentityState: () =>
          E2eeService.instance.checkLocalIdentityState(userId: userId),
      checkLocalEd25519IdentityState: () =>
          GroupE2eeService.instance.checkLocalEd25519IdentityState(
            userId: userId,
          ),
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
      if (storageState == LocalIdentityStorageState.present &&
          existingPending == null) {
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

    // 6. Hapus pending marker (aman bila gagal karena RPC bersifat idempoten).
    final clearedPending = await clearPendingCleanSlate(
      userId: userId,
      prefsProvider: ports.prefsProvider,
    );
    if (!clearedPending) {
      _logger.w(
        'Pending clean slate gagal dihapus untuk $userId; eksekusi ulang tetap idempoten.',
      );
    }
    clearOnboardingArmed(userId);
    await writeDecision(
      userId: userId,
      decision: CleanSlateDecision.completed,
      prefsProvider: ports.prefsProvider,
    );
    await markRetroactiveDone(userId, prefsProvider: ports.prefsProvider);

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
    required Future<List<ResetRoomScope>> Function() fetchAllRoomScopes,
    required Future<RoomResetMarkerResult> Function(
      String roomId,
      DateTime cutoffUtc,
    ) markServerRoomAtCutoff,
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
    if (!hasDirtyPreCutoffHistory) {
      await markRetroactiveDone(userId, prefsProvider: prefsProvider);
      return const RetroactiveCleanSlateResult(
        status: RetroactiveCleanSlateStatus.skippedNoDirtyHistory,
      );
    }

    final cutoffUtc = serverKeyUpdatedAtUtc?.toUtc();
    final nowUtc = serverNowUtc.toUtc();
    final proven = localFingerprintsMatchServer &&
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

    await markRetroactiveDone(userId, prefsProvider: prefsProvider);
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
      final xState =
          await E2eeService.instance.checkLocalIdentityState(userId: userId);
      final edState = await GroupE2eeService.instance
          .checkLocalEd25519IdentityState(userId: userId);
      final serverX = profile.e2eePublicKey;
      final serverEd = profile.ed25519IdentityKey;
      String? localX;
      String? localEd;
      if (xState == LocalIdentityStorageState.present &&
          edState == LocalIdentityStorageState.present) {
        localX = await E2eeService.instance
            .readExistingLocalPublicKeyB64(userId: userId);
        final edBytes = await GroupE2eeService.instance
            .getIdentityPublicKey(userId: userId);
        localEd = base64Encode(edBytes);
      }
      final fingerprintsMatch = serverX != null &&
          serverX.isNotEmpty &&
          serverEd != null &&
          serverEd.isNotEmpty &&
          localX != null &&
          localX.isNotEmpty &&
          localEd != null &&
          localEd.isNotEmpty &&
          E2eeService.getPublicKeyFingerprint(serverX) ==
              E2eeService.getPublicKeyFingerprint(localX) &&
          E2eeService.getPublicKeyFingerprint(serverEd) ==
              E2eeService.getPublicKeyFingerprint(localEd);

      final serverNowUtc = await authRepo.getServerTimeStrict();
      final cutoffUtc = profile.e2eeKeyUpdatedAt?.toUtc();
      final hasDirty = await LocalMessageDatabase.instance
          .hasAnyUndecryptableOrPreCutoffRoomSummary(cutoffUtc);
      final readableCount = cutoffUtc != null
          ? await LocalMessageDatabase.instance
              .countReadableNonSentinelMessagesUpTo(cutoffUtc)
          : 1;

      final result = await evaluateAndRunRetroactiveCleanSlate(
        userId: userId,
        isMasterSession: true,
        serverKeyUpdatedAtUtc: cutoffUtc,
        serverNowUtc: serverNowUtc,
        localFingerprintsMatchServer: fingerprintsMatch,
        readableNonSentinelCountAtOrBeforeCutoff: readableCount,
        hasDirtyPreCutoffHistory: hasDirty,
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

  /// Pembersihan manual eksplisit oleh pengguna ketika cutoff otomatis tidak
  /// dapat dibuktikan (C29 / R10). Hanya dijalankan sesudah konfirmasi tertulis.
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

    final authRepo = ref.read(authRepositoryProvider);
    final chatRepo = ref.read(chatRepositoryProvider);
    try {
      final serverNowUtc = await authRepo.getServerTimeStrict();
      final rows = await chatRepo.fetchAllUserRoomScopes();
      var clearedCount = 0;
      var heldCount = 0;
      for (final row in rows) {
        if (row.roomId.isEmpty) continue;
        final res = await chatRepo.markRoomHistoryClearedForReset(
          row.roomId,
          serverNowUtc,
        );
        if (res.isHeld) {
          heldCount++;
          continue;
        }
        final cutoff = res.clearedAtUtc ?? serverNowUtc;
        await LocalMessageDatabase.instance
            .deleteRoomMessagesUpTo(row.roomId, cutoff);
        await LocalMessageDatabase.instance
            .clearRoomCacheSummaryUpTo(row.roomId, cutoff);
        await LocalMessageDatabase.instance
            .deleteRoomCallsUpTo(row.roomId, cutoff);
        await LocalMessageDatabase.instance
            .saveRoomHistoryClearedMeta(row.roomId, cutoff);
        clearedCount++;
      }
      await markRetroactiveDone(userId);
      dismissRetroactiveNotice();
      ChatRepository.clearAllSessionCaches();
      try {
        unawaited(
          ref
              .read(chatRoomsProvider.notifier)
              .reloadFromLocalCache(syncRemoteInBackground: true),
        );
      } catch (_) {}
      return CleanSlateResult(
        completed: true,
        clearedRoomCount: clearedCount,
        heldRoomCount: heldCount,
      );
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
