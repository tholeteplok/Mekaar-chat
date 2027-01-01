import 'dart:async';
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
  Future<SharedPreferences> Function()? prefsOverrideForTest;

  @visibleForTesting
  void resetForTest() {
    _notifierResetHandler = null;
    _inMemoryCancelEpoch = 0;
    cancelNativeOverrideForTest = null;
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

  /// Menaikkan epoch batal persisten & mencatat tombstone [generation] opsional.
  Future<int> bumpCancelEpochAndRecordTombstone({
    String? generation,
    SharedPreferences? prefs,
  }) async {
    final p = prefs ?? await _getPrefsOrNull();
    if (p == null) {
      _inMemoryCancelEpoch += 1;
      return _inMemoryCancelEpoch;
    }
    final current = await readPersistedCancelEpoch(prefs: p);
    final nextEpoch = current + 1;
    _inMemoryCancelEpoch = nextEpoch;
    await p.setInt(cancelEpochPrefKey, nextEpoch);
    if (generation != null && generation.isNotEmpty) {
      final existing =
          List<String>.from(p.getStringList(cancelledGenerationsPrefKey) ?? []);
      existing.remove(generation);
      existing.add(generation);
      final trimmed = existing.length > maxCancelledGenerations
          ? existing.sublist(existing.length - maxCancelledGenerations)
          : existing;
      await p.setStringList(cancelledGenerationsPrefKey, trimmed);
    }
    return nextEpoch;
  }

  /// Membatalkan job & vault native Android beserta tombstone opsional.
  Future<void> cancelNativeOfflineFlush({
    String? generation,
    int? cancelEpoch,
    bool rethrowOnError = false,
  }) async {
    final override = cancelNativeOverrideForTest;
    if (override != null) {
      try {
        await override(generation: generation, cancelEpoch: cancelEpoch);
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
        if (generation != null && generation.isNotEmpty)
          'generation': generation,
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
  /// Bila [rethrowOnError] bernilai `true` (misal pada `deleteAccount` local wipe),
  /// kegagalan dilempar kembali agar masuk ke daftar `failedSteps`.
  Future<void> teardownOnSessionExit({
    required String reason,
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

    // 2. Naikkan cancel epoch persisten + kumpulkan seluruh generation di antrean.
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
          final genMatch = RegExp(r'"generation"\s*:\s*"([^"]+)"').firstMatch(entry);
          final gen = genMatch?.group(1);
          if (gen != null && gen.isNotEmpty) {
            queueGenerations.add(gen);
          }
        }
      }
      if (queueGenerations.isEmpty) {
        nextEpoch = await bumpCancelEpochAndRecordTombstone(prefs: prefs);
      } else {
        for (final gen in queueGenerations) {
          nextEpoch = await bumpCancelEpochAndRecordTombstone(
            generation: gen,
            prefs: prefs,
          );
        }
      }
    } on MissingPluginException {
      // Abaikan di lingkungan headless/test tanpa plugin prefs.
    } catch (e) {
      errors.add(e);
      _logger.w('SOS teardown epoch warning ($reason): $e');
    }

    // 3. Batalkan job & hapus vault terenkripsi native Android secara global
    // (generation: null) agar logout/wipe selalu membersihkan seluruh generasi.
    try {
      await cancelNativeOfflineFlush(
        generation: null,
        cancelEpoch: nextEpoch ?? (_inMemoryCancelEpoch + 1),
        rethrowOnError: rethrowOnError,
      );
    } catch (e) {
      errors.add(e);
      _logger.w('SOS teardown native cancel warning ($reason): $e');
    }

    // 4. Hapus antrean SOS offline lokal.
    try {
      prefs ??= await _getPrefsOrNull();
      if (prefs != null) {
        await prefs.remove(pendingSosQueueKey);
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
