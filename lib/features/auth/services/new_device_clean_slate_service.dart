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

  static String pendingKeyFor(String userId) => '$pendingMarkerPrefix$userId';

  final Set<String> _armedUserIds = <String>{};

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

  /// True bila jalur latar (realtime, room status, protocol v2) harus
  /// melewatkan pembuatan identitas baru karena clean slate sedang/akan jalan.
  Future<bool> shouldSkipBackgroundIdentityInit(
    String? userId, {
    Future<SharedPreferences> Function()? prefsProvider,
  }) async {
    if (userId == null || userId.isEmpty) return false;
    if (_armedUserIds.contains(userId)) return true;
    return hasPendingCleanSlate(userId, prefsProvider: prefsProvider);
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

    return CleanSlateResult(
      completed: true,
      clearedRoomCount: clearedCount,
      heldRoomCount: heldCount,
    );
  }
}
