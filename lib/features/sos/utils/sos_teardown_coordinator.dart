import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Koordinator teardown SOS terpusat yang dipanggil oleh seluruh jalur keluar
/// sesi (logout, signOut repository, delete-wipe, ganti akun, remote logout,
/// suspensi, new-password, splash 2FA, dan listener `AuthChangeEvent.signedOut`).
///
/// Menjamin:
/// 1. Epoch batal dinaikkan & tombstone persisten dicatat secara sinkron di prefs.
/// 2. Job & vault native Android dibatalkan bersama tombstone (`cancelSosOfflineFlush`).
/// 3. Antrean offline `pending_sos_queue` dihapus (diawali `reload()` agar tak basi).
/// 4. State/timer/heartbeat/stream `SOSNotifier` yang terdaftar di-reset seketika.
class SosTeardownCoordinator {
  SosTeardownCoordinator._();
  static final SosTeardownCoordinator instance = SosTeardownCoordinator._();

  static final Logger _logger = Logger();
  static const MethodChannel _workChannel =
      MethodChannel('com.mekaar.mekaar_chat/call_intent');

  static const String pendingSosQueueKey = 'pending_sos_queue';
  static const String terminalNoticePrefKey = 'sos_terminal_notice_v1';
  static const String cancelEpochPrefKey = 'sos_cancel_epoch_v1';
  static const String ownerCancelEpochPrefPrefix = 'sos_cancel_epoch_owner_';
  static const String cancelledGenerationsPrefKey =
      'sos_cancelled_generations_v1';
  static const int maxCancelledGenerations = 20;

  static String ownerCancelEpochPrefKey(String userId) =>
      '$ownerCancelEpochPrefPrefix${userId.trim()}';

  Future<void> Function()? _notifierResetHandler;
  Future<void> Function({String? expectedUserId})? _scopedNotifierResetHandler;
  int _inMemoryCancelEpoch = 0;
  final Map<String, int> _inMemoryOwnerCancelEpochs = <String, int>{};
  Future<void> _queueLockChain = Future<void>.value();

  int get currentCancelEpoch => _inMemoryCancelEpoch;

  int currentOwnerCancelEpoch(String userId) =>
      _inMemoryOwnerCancelEpochs[userId.trim()] ?? 0;

  /// Menjalankan operasi read-modify-write antrean SOS secara terserialisasi
  /// agar generasi baru yang masuk di tengah `await` tidak tertimpa snapshot lama (K6 / P0 #3).
  Future<T> withQueueLock<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    final prev = _queueLockChain;
    _queueLockChain = prev.catchError((_) {}).then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  @visibleForTesting
  Future<void> Function({String? generation, int? cancelEpoch})?
      cancelNativeOverrideForTest;

  @visibleForTesting
  Future<void> Function({
    String? userId,
    String? generation,
    Iterable<String>? generations,
    int? cancelEpoch,
  })? cancelNativeBatchOverrideForTest;

  @visibleForTesting
  Future<SharedPreferences> Function()? prefsOverrideForTest;

  @visibleForTesting
  void resetForTest() {
    _notifierResetHandler = null;
    _scopedNotifierResetHandler = null;
    _inMemoryCancelEpoch = 0;
    _inMemoryOwnerCancelEpochs.clear();
    _queueLockChain = Future<void>.value();
    cancelNativeOverrideForTest = null;
    cancelNativeBatchOverrideForTest = null;
    prefsOverrideForTest = null;
  }

  void registerNotifierReset(Future<void> Function() handler) {
    _notifierResetHandler = handler;
  }

  void unregisterNotifierReset(Future<void> Function() handler) {
    if (identical(_notifierResetHandler, handler)) {
      _notifierResetHandler = null;
    }
  }

  void registerScopedNotifierReset(
    Future<void> Function({String? expectedUserId}) handler,
  ) {
    _scopedNotifierResetHandler = handler;
  }

  void unregisterScopedNotifierReset(
    Future<void> Function({String? expectedUserId}) handler,
  ) {
    if (identical(_scopedNotifierResetHandler, handler)) {
      _scopedNotifierResetHandler = null;
    }
  }

  Future<SharedPreferences> _getPrefs() async {
    final override = prefsOverrideForTest;
    if (override != null) return override();
    return SharedPreferences.getInstance();
  }

  Future<SharedPreferences?> _getPrefsOrNull() async {
    try {
      return await _getPrefs();
    } on MissingPluginException {
      return null;
    }
  }

  /// Membaca epoch batal global terbaru dari disk (sesudah `reload()` best-effort).
  Future<int> readPersistedCancelEpoch({SharedPreferences? prefs}) async {
    final p = prefs ?? await _getPrefsOrNull();
    if (p == null) return _inMemoryCancelEpoch;
    try {
      await p.reload();
    } catch (_) {}
    final persisted = p.getInt(cancelEpochPrefKey) ?? 0;
    if (persisted > _inMemoryCancelEpoch) {
      _inMemoryCancelEpoch = persisted;
    }
    return _inMemoryCancelEpoch;
  }

  /// Membaca epoch batal khusus milik [userId] dari disk (K3 / P0 #2).
  Future<int> readPersistedOwnerCancelEpoch(
    String userId, {
    SharedPreferences? prefs,
  }) async {
    final uid = userId.trim();
    if (uid.isEmpty) return 0;
    final p = prefs ?? await _getPrefsOrNull();
    final mem = _inMemoryOwnerCancelEpochs[uid] ?? 0;
    if (p == null) return mem;
    try {
      await p.reload();
    } catch (_) {}
    final persisted = p.getInt(ownerCancelEpochPrefKey(uid)) ?? 0;
    final best = math.max(persisted, mem);
    _inMemoryOwnerCancelEpochs[uid] = best;
    return best;
  }

  /// Memeriksa apakah [generation] atau [epoch] sudah tercatat dalam tombstone batal.
  Future<bool> isCancelledTombstone({
    String? userId,
    String? generation,
    int? epoch,
    SharedPreferences? prefs,
  }) async {
    final p = prefs ?? await _getPrefsOrNull();
    if (p == null) return false;
    final uid = userId?.trim() ?? '';
    final effectiveEpoch = uid.isNotEmpty
        ? await readPersistedOwnerCancelEpoch(uid, prefs: p)
        : await readPersistedCancelEpoch(prefs: p);
    if (epoch != null && epoch < effectiveEpoch) {
      return true;
    }
    if (generation != null && generation.isNotEmpty) {
      final list = p.getStringList(cancelledGenerationsPrefKey) ?? const [];
      if (list.contains(generation)) return true;
    }
    return false;
  }

  Future<void> recordCancelledGenerations({
    Iterable<String> generations = const [],
    SharedPreferences? prefs,
  }) async {
    final validGens = generations
        .map((g) => g.trim())
        .where((g) => g.isNotEmpty)
        .toList(growable: false);
    if (validGens.isEmpty) return;
    final p = prefs ?? await _getPrefsOrNull();
    if (p == null) return;
    final existing =
        List<String>.from(p.getStringList(cancelledGenerationsPrefKey) ?? []);
    for (final generation in validGens) {
      existing.remove(generation);
      existing.add(generation);
    }
    final trimmed = existing.length > maxCancelledGenerations
        ? existing.sublist(existing.length - maxCancelledGenerations)
        : existing;
    await p.setStringList(cancelledGenerationsPrefKey, trimmed);
  }

  /// Menaikkan epoch batal persisten khusus [userId] secara monotonik &
  /// mencatat tombstone seluruh [generations] tanpa memengaruhi akun lain (K3 / P0 #2).
  Future<int> bumpOwnerCancelEpochAndRecordTombstones({
    required String userId,
    Iterable<String> generations = const [],
    SharedPreferences? prefs,
  }) async {
    final uid = userId.trim();
    if (uid.isEmpty) return 0;
    final p = prefs ?? await _getPrefsOrNull();
    if (p == null) {
      final next = (_inMemoryOwnerCancelEpochs[uid] ?? 0) + 1;
      _inMemoryOwnerCancelEpochs[uid] = next;
      return next;
    }
    final current = await readPersistedOwnerCancelEpoch(uid, prefs: p);
    final nextEpoch = math.max(current, _inMemoryOwnerCancelEpochs[uid] ?? 0) + 1;
    _inMemoryOwnerCancelEpochs[uid] = nextEpoch;
    await p.setInt(ownerCancelEpochPrefKey(uid), nextEpoch);
    await recordCancelledGenerations(generations: generations, prefs: p);
    return nextEpoch;
  }

  /// Menaikkan epoch batal persisten secara monotonik & mencatat tombstone
  /// seluruh [generations] yang diberikan.
  Future<int> bumpCancelEpochAndRecordTombstones({
    Iterable<String> generations = const [],
    SharedPreferences? prefs,
  }) async {
    final p = prefs ?? await _getPrefsOrNull();
    if (p == null) {
      _inMemoryCancelEpoch += 1;
      return _inMemoryCancelEpoch;
    }
    final current = await readPersistedCancelEpoch(prefs: p);
    final nextEpoch = math.max(current, _inMemoryCancelEpoch) + 1;
    _inMemoryCancelEpoch = nextEpoch;
    await p.setInt(cancelEpochPrefKey, nextEpoch);
    await recordCancelledGenerations(generations: generations, prefs: p);
    return nextEpoch;
  }

  /// Menaikkan epoch batal persisten & mencatat tombstone [generation] opsional.
  Future<int> bumpCancelEpochAndRecordTombstone({
    String? generation,
    SharedPreferences? prefs,
  }) {
    return bumpCancelEpochAndRecordTombstones(
      generations:
          (generation != null && generation.isNotEmpty) ? [generation] : const [],
      prefs: prefs,
    );
  }

  /// Membatalkan job & vault native Android beserta tombstone opsional.
  /// Fail-closed: menolak cancel global tanpa `userId` maupun `generations` (K1/K3).
  Future<void> cancelNativeOfflineFlush({
    String? userId,
    String? generation,
    Iterable<String>? generations,
    int? cancelEpoch,
    bool rethrowOnError = false,
  }) async {
    final cleanUid = userId?.trim() ?? '';
    final genList = <String>{
      if (generation != null && generation.isNotEmpty) generation.trim(),
      if (generations != null)
        ...generations.map((g) => g.trim()).where((g) => g.isNotEmpty),
    }.toList(growable: false);
    if (cleanUid.isEmpty && genList.isEmpty) {
      _logger.w('cancelNativeOfflineFlush diabaikan: userId & generations kosong.');
      return;
    }
    final batchOverride = cancelNativeBatchOverrideForTest;
    if (batchOverride != null) {
      try {
        await batchOverride(
          userId: cleanUid.isNotEmpty ? cleanUid : null,
          generation: generation,
          generations: genList.isEmpty ? null : genList,
          cancelEpoch: cancelEpoch,
        );
      } on MissingPluginException {
        // Kanal native tidak tersedia di lingkungan headless/test.
      } catch (e) {
        if (rethrowOnError) rethrow;
        _logger.w('cancelNativeOfflineFlush batch override warning: $e');
      }
      return;
    }
    final override = cancelNativeOverrideForTest;
    if (override != null) {
      try {
        await override(
          generation: generation,
          cancelEpoch: cancelEpoch,
        );
      } on MissingPluginException {
        // Kanal native tidak tersedia di lingkungan headless/test.
      } catch (e) {
        if (rethrowOnError) rethrow;
        _logger.w('cancelNativeOfflineFlush override warning: $e');
      }
      return;
    }
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _workChannel.invokeMethod('cancelSosOfflineFlush', {
        if (cleanUid.isNotEmpty) 'userId': cleanUid,
        if (generation != null && generation.isNotEmpty)
          'generation': generation,
        if (genList.isNotEmpty) 'generations': genList,
        if (cancelEpoch != null) 'cancelEpoch': cancelEpoch,
      });
    } on MissingPluginException {
      // Kanal native tidak tersedia di lingkungan headless/test.
    } catch (e) {
      if (rethrowOnError) rethrow;
      _logger.w('cancelNativeOfflineFlush warning: $e');
    }
  }

  /// Teardown SOS menyeluruh untuk seluruh jalur keluar sesi / ganti akun.
  ///
  /// K3 / P0 #2: `expectedUserId` WAJIB terisi dan non-kosong. Bila kosong atau
  /// tidak diketahui, tidak ada penghapusan destruktif global yang dijalankan
  /// agar teardown akun yang tidak teridentifikasi tidak pernah menyentuh data akun lain.
  Future<void> teardownOnSessionExit({
    required String reason,
    String? expectedUserId,
    bool rethrowOnError = false,
  }) async {
    final cleanUid = expectedUserId?.trim() ?? '';
    if (cleanUid.isEmpty) {
      _logger.w(
        'SOS teardown ($reason) dilewati fail-closed: expectedUserId kosong/tidak diketahui.',
      );
      return;
    }

    final errors = <Object>[];

    // 1. Reset notifier aktif hanya bila sesi saat ini bukan milik akun berbeda.
    final scopedReset = _scopedNotifierResetHandler;
    if (scopedReset != null) {
      try {
        await scopedReset(expectedUserId: cleanUid);
      } catch (e) {
        errors.add(e);
        _logger.w('SOS teardown scoped notifier reset warning ($reason): $e');
      }
    } else {
      final resetHandler = _notifierResetHandler;
      if (resetHandler != null) {
        try {
          await resetHandler();
        } catch (e) {
          errors.add(e);
          _logger.w('SOS teardown notifier reset warning ($reason): $e');
        }
      }
    }

    // 2. Di bawah lock antrean terserialisasi (K6): kumpulkan & hapus hanya entri
    //    milik cleanUid (pertahankan entri akun lain & entri legacy tanpa pemilik),
    //    naikkan owner epoch cleanUid, dan hapus notice milik cleanUid saja.
    int? nextOwnerEpoch;
    final queueGenerations = <String>[];
    try {
      await withQueueLock(() async {
        final prefs = await _getPrefsOrNull();
        if (prefs != null) {
          try {
            await prefs.reload();
          } catch (_) {}
          final queue = prefs.getStringList(pendingSosQueueKey) ?? const [];
          final kept = <String>[];
          for (final entry in queue) {
            bool isOwnedByExitingUser = false;
            try {
              final decoded = jsonDecode(entry);
              if (decoded is Map<String, dynamic>) {
                final entryOwner = (decoded['userId'] as String? ?? '').trim();
                if (entryOwner == cleanUid) {
                  isOwnedByExitingUser = true;
                  final gen = (decoded['generation'] as String? ?? '').trim();
                  if (gen.isNotEmpty) {
                    queueGenerations.add(gen);
                  }
                }
              }
            } catch (_) {
              // Pertahankan entri yang tidak terbukti milik cleanUid.
            }
            if (!isOwnedByExitingUser) {
              kept.add(entry);
            }
          }
          nextOwnerEpoch = await bumpOwnerCancelEpochAndRecordTombstones(
            userId: cleanUid,
            generations: queueGenerations,
            prefs: prefs,
          );
          if (kept.length != queue.length) {
            if (kept.isEmpty) {
              await prefs.remove(pendingSosQueueKey);
            } else {
              await prefs.setStringList(pendingSosQueueKey, kept);
            }
          }

          final rawNotice = prefs.getString(terminalNoticePrefKey);
          if (rawNotice != null && rawNotice.isNotEmpty) {
            try {
              final decoded = jsonDecode(rawNotice);
              final noticeUid = decoded is Map<String, dynamic>
                  ? (decoded['userId'] as String? ?? '').trim()
                  : '';
              if (noticeUid == cleanUid) {
                await prefs.remove(terminalNoticePrefKey);
              }
            } catch (_) {
              // Jangan hapus notice korup jika tidak terbukti milik cleanUid.
            }
          }
        } else {
          nextOwnerEpoch = await bumpOwnerCancelEpochAndRecordTombstones(
            userId: cleanUid,
          );
        }
      });
    } on MissingPluginException {
      // Abaikan di lingkungan headless/test tanpa plugin prefs.
    } catch (e) {
      errors.add(e);
      _logger.w('SOS teardown queue/epoch warning ($reason): $e');
    }

    // 3. Batalkan job & hapus vault native Android khusus milik cleanUid.
    try {
      await cancelNativeOfflineFlush(
        userId: cleanUid,
        generation: null,
        generations: queueGenerations,
        cancelEpoch: nextOwnerEpoch ?? (currentOwnerCancelEpoch(cleanUid) + 1),
        rethrowOnError: rethrowOnError,
      );
    } catch (e) {
      errors.add(e);
      _logger.w('SOS teardown native cancel warning ($reason): $e');
    }

    if (rethrowOnError && errors.isNotEmpty) {
      throw errors.first;
    }
  }
}
