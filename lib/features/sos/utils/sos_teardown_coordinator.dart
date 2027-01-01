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
  static const String cancelledGenerationsPrefKey =
      'sos_cancelled_generations_v1';
  static const int maxCancelledGenerations = 20;

  Future<void> Function()? _notifierResetHandler;
  int _inMemoryCancelEpoch = 0;

  int get currentCancelEpoch => _inMemoryCancelEpoch;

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
    _inMemoryCancelEpoch = 0;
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

  /// Membaca epoch batal terbaru dari disk (sesudah `reload()` best-effort).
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

  /// Memeriksa apakah [generation] atau [epoch] sudah tercatat dalam tombstone batal.
  Future<bool> isCancelledTombstone({
    String? generation,
    int? epoch,
    SharedPreferences? prefs,
  }) async {
    final p = prefs ?? await _getPrefsOrNull();
    if (p == null) return false;
    final persistedEpoch = await readPersistedCancelEpoch(prefs: p);
    if (epoch != null && epoch < persistedEpoch) {
      return true;
    }
    if (generation != null && generation.isNotEmpty) {
      final list = p.getStringList(cancelledGenerationsPrefKey) ?? const [];
      if (list.contains(generation)) return true;
    }
    return false;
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
    final validGens = generations
        .map((g) => g.trim())
        .where((g) => g.isNotEmpty)
        .toList(growable: false);
    if (validGens.isNotEmpty) {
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
  Future<void> cancelNativeOfflineFlush({
    String? userId,
    String? generation,
    Iterable<String>? generations,
    int? cancelEpoch,
    bool rethrowOnError = false,
  }) async {
    final genList = <String>{
      if (generation != null && generation.isNotEmpty) generation,
      if (generations != null)
        ...generations.map((g) => g.trim()).where((g) => g.isNotEmpty),
    }.toList(growable: false);
    final batchOverride = cancelNativeBatchOverrideForTest;
    if (batchOverride != null) {
      try {
        await batchOverride(
          userId: userId,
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
        if (userId != null && userId.isNotEmpty) 'userId': userId,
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
  /// Bila [expectedUserId] diisi, hanya antrean/vault/notice milik pengguna itu
  /// (serta entri legacy tanpa pemilik) yang dibersihkan agar teardown lambat
  /// akun lama tidak menghapus data akun baru yang sudah login.
  Future<void> teardownOnSessionExit({
    required String reason,
    String? expectedUserId,
    bool rethrowOnError = false,
  }) async {
    final errors = <Object>[];

    // 1. Reset notifier aktif lebih dulu agar timer/heartbeat/stream berhenti instan.
    final resetHandler = _notifierResetHandler;
    if (resetHandler != null) {
      try {
        await resetHandler();
      } catch (e) {
        errors.add(e);
        _logger.w('SOS teardown notifier reset warning ($reason): $e');
      }
    }

    // 2. Naikkan cancel epoch persisten + kumpulkan seluruh generation relevan.
    int? nextEpoch;
    final queueGenerations = <String>[];
    SharedPreferences? prefs;
    try {
      prefs = await _getPrefsOrNull();
      if (prefs != null) {
        try {
          await prefs.reload();
        } catch (_) {}
        final queue = prefs.getStringList(pendingSosQueueKey) ?? const [];
        for (final entry in queue) {
          if (expectedUserId != null && expectedUserId.isNotEmpty) {
            try {
              final decoded = jsonDecode(entry);
              if (decoded is Map<String, dynamic>) {
                final entryOwner = (decoded['userId'] as String? ?? '').trim();
                if (entryOwner.isNotEmpty && entryOwner != expectedUserId) {
                  continue;
                }
              }
            } catch (_) {}
          }
          final genMatch =
              RegExp(r'"generation"\s*:\s*"([^"]+)"').firstMatch(entry);
          final gen = genMatch?.group(1);
          if (gen != null && gen.isNotEmpty) {
            queueGenerations.add(gen);
          }
        }
      }
      nextEpoch = await bumpCancelEpochAndRecordTombstones(
        generations: queueGenerations,
        prefs: prefs,
      );
    } on MissingPluginException {
      // Abaikan di lingkungan headless/test tanpa plugin prefs.
    } catch (e) {
      errors.add(e);
      _logger.w('SOS teardown epoch warning ($reason): $e');
    }

    // 3. Batalkan job & hapus vault terenkripsi native Android.
    try {
      await cancelNativeOfflineFlush(
        userId: expectedUserId,
        generation: null,
        generations: queueGenerations,
        cancelEpoch: nextEpoch ?? (_inMemoryCancelEpoch + 1),
        rethrowOnError: rethrowOnError,
      );
    } catch (e) {
      errors.add(e);
      _logger.w('SOS teardown native cancel warning ($reason): $e');
    }

    // 4. Hapus antrean SOS offline lokal (bersyarat expectedUserId bila diberikan).
    try {
      prefs ??= await _getPrefsOrNull();
      if (prefs != null) {
        if (expectedUserId != null && expectedUserId.isNotEmpty) {
          final queue = prefs.getStringList(pendingSosQueueKey) ?? const [];
          final kept = <String>[];
          for (final entry in queue) {
            try {
              final decoded = jsonDecode(entry);
              if (decoded is Map<String, dynamic>) {
                final entryOwner = (decoded['userId'] as String? ?? '').trim();
                if (entryOwner.isNotEmpty && entryOwner != expectedUserId) {
                  kept.add(entry);
                }
              }
            } catch (_) {}
          }
          if (kept.isEmpty) {
            await prefs.remove(pendingSosQueueKey);
          } else {
            await prefs.setStringList(pendingSosQueueKey, kept);
          }

          final rawNotice = prefs.getString(terminalNoticePrefKey);
          if (rawNotice != null && rawNotice.isNotEmpty) {
            try {
              final decoded = jsonDecode(rawNotice);
              final noticeUid = decoded is Map<String, dynamic>
                  ? (decoded['userId'] as String? ?? '').trim()
                  : '';
              if (noticeUid.isEmpty || noticeUid == expectedUserId) {
                await prefs.remove(terminalNoticePrefKey);
              }
            } catch (_) {
              await prefs.remove(terminalNoticePrefKey);
            }
          }
        } else {
          await prefs.remove(pendingSosQueueKey);
          await prefs.remove(terminalNoticePrefKey);
        }
      }
    } on MissingPluginException {
      // Abaikan di lingkungan headless/test tanpa plugin prefs.
    } catch (e) {
      errors.add(e);
      _logger.w('SOS teardown queue remove warning ($reason): $e');
    }

    if (rethrowOnError && errors.isNotEmpty) {
      throw errors.first;
    }
  }
}
