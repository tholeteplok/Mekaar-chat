import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/constants/webrtc_config.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../data/models/guardian_model.dart';
import '../../../data/models/sos_session_model.dart';
import '../../../data/repositories/sos_repository.dart';
import '../../../data/services/aegis_memory_guard_service.dart';
import '../../../data/services/aegis_safety_signature_service.dart';
import '../../../data/services/local_message_database.dart';
import '../../../data/services/protocol_v2_service.dart';
import '../../../data/services/location_service.dart';
import '../../../data/services/sos_streaming_service.dart';
import '../../../data/services/supabase_service.dart';
import '../../../data/services/trip_monitor_service.dart';
import '../../../data/services/turn_credentials_service.dart';
import '../../../data/services/notification_service.dart';
import '../../auth/providers/auth_provider.dart';
import '../../guardian/providers/guardian_provider.dart';
import '../utils/sos_teardown_coordinator.dart';
import '../../../core/services/haptic_service.dart';

// Repository Provider
final sosRepositoryProvider = Provider<SOSRepository>((ref) {
  final supabaseService = ref.watch(supabaseServiceProvider);
  return SOSRepository(supabaseService);
});

/// Notifier untuk mengontrol aktivasi fitur Darurat SOS & Guardian secara modular.
/// Default: `true` (aktif). Jika `false`, seluruh tombol SOS disembunyikan dan Duress PIN dinonaktifkan.
class SOSFeatureEnabledNotifier extends StateNotifier<bool> {
  static const String prefKey = 'sos_feature_enabled';
  final SharedPreferences? _prefs;

  SOSFeatureEnabledNotifier([this._prefs, bool? initialValue])
      : super(initialValue ?? (_prefs?.getBool(prefKey) ?? true)) {
    if (initialValue == null && _prefs == null) {
      _loadState();
    }
  }

  void _loadState() {
    SharedPreferences.getInstance().then((prefs) {
      if (mounted) {
        state = prefs.getBool(prefKey) ?? true;
      }
    });
  }

  Future<void> setEnabled(bool enabled) async {
    state = enabled;
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    await prefs.setBool(prefKey, enabled);
  }
}

final sosFeatureEnabledProvider =
    StateNotifierProvider<SOSFeatureEnabledNotifier, bool>((ref) {
  return SOSFeatureEnabledNotifier();
});

/// Ambang umur sesi SOS yang memerlukan konfirmasi ulang pengguna saat aplikasi dibuka (`SG-02`).
const Duration sosResumeConfirmationThreshold = Duration(minutes: 30);

/// TTL antrean SOS offline di Dart & native (Keputusan §2).
const Duration sosQueueExpiryDuration = Duration(minutes: 30);

/// Interval heartbeat server tanpa koordinat agar sesi tetap hidup saat korban diam / GPS mati (Keputusan §3).
const Duration sosHeartbeatInterval = Duration(minutes: 5);

/// Menentukan apakah sesi SOS lama perlu konfirmasi ulang pengguna sebelum lanjut stream (`SG-02`).
bool shouldRequireSosResumeConfirmation({
  required DateTime startedAt,
  DateTime? now,
  Duration threshold = sosResumeConfirmationThreshold,
}) {
  final referenceNow = (now ?? DateTime.now()).toUtc();
  return referenceNow.difference(startedAt.toUtc()) >= threshold;
}

/// Menambahkan payload SOS offline ke antrean multi-slot tanpa menimpa entri sebelumnya (`SG-10`).
List<String> appendPendingSosPayload(
  List<String> existingQueue,
  String newEntryJson, {
  int maxEntries = 5,
}) {
  final updated = [...existingQueue, newEntryJson];
  if (updated.length > maxEntries) {
    return updated.sublist(updated.length - maxEntries);
  }
  return updated;
}

/// Memeriksa apakah ada minimal satu guardian aktif & belum kedaluwarsa yang diberi izin `mic` (`SG-04`).
bool hasAnyActiveGuardianWithMicPermission(
  List<Guardian> guardians, {
  DateTime? now,
}) {
  final refNow = (now ?? DateTime.now()).toUtc();
  return guardians.any(
    (g) =>
        isGuardianRelationActiveAt(
          status: g.status,
          expiresAt: g.expiresAt,
          now: refNow,
        ) &&
        g.permissions['mic'] == true,
  );
}

// State definition
enum SOSStatus { idle, activating, active, queuedOffline, failed, ending }

class SOSState {
  final SOSStatus status;
  final SOSSession? activeSession;
  final String? message;
  final bool isGpsStreaming;
  final bool isAudioStreaming;
  final bool isVideoStreaming;
  final int elapsedSeconds;
  final bool micPermissionDenied; // true jika mic gagal diakses
  final bool locationPermissionDenied; // true jika izin lokasi ditolak permanen
  final bool needsInactivityAck; // prompt "Apakah Anda Aman?" sebelum auto-end
  final bool signatureDegraded; // true jika kunci Ed25519 hilang/gagal/mismatch (Keputusan §6)
  final bool needsResumeConfirmation; // konfirmasi ulang bila sesi SOS lama dilanjutkan (SG-02)
  final bool endedByServer; // true bila sesi ditutup server (auto_ended / ended)
  final String? serverEndedReason; // alasan terminal dari server
  final bool queueExpiredNotice; // true bila antrean SOS offline kedaluwarsa (> 30 menit)

  SOSState({
    this.status = SOSStatus.idle,
    this.activeSession,
    this.message,
    this.isGpsStreaming = false,
    this.isAudioStreaming = false,
    this.isVideoStreaming = false,
    this.elapsedSeconds = 0,
    this.micPermissionDenied = false,
    this.locationPermissionDenied = false,
    this.needsInactivityAck = false,
    this.signatureDegraded = false,
    this.needsResumeConfirmation = false,
    this.endedByServer = false,
    this.serverEndedReason,
    this.queueExpiredNotice = false,
  });

  bool get isSOSActive => status == SOSStatus.active && activeSession != null;

  SOSState copyWith({
    SOSStatus? status,
    SOSSession? activeSession,
    String? message,
    bool? isGpsStreaming,
    bool? isAudioStreaming,
    bool? isVideoStreaming,
    int? elapsedSeconds,
    bool? micPermissionDenied,
    bool? locationPermissionDenied,
    bool? needsInactivityAck,
    bool? signatureDegraded,
    bool? needsResumeConfirmation,
    bool? endedByServer,
    String? serverEndedReason,
    bool? queueExpiredNotice,
    bool clearActiveSession = false,
    bool clearMessage = false,
    bool clearServerEndedReason = false,
  }) {
    return SOSState(
      status: status ?? this.status,
      activeSession: clearActiveSession
          ? null
          : (activeSession ?? this.activeSession),
      message: clearMessage ? null : (message ?? this.message),
      isGpsStreaming: isGpsStreaming ?? this.isGpsStreaming,
      isAudioStreaming: isAudioStreaming ?? this.isAudioStreaming,
      isVideoStreaming: isVideoStreaming ?? this.isVideoStreaming,
      elapsedSeconds: elapsedSeconds ?? this.elapsedSeconds,
      micPermissionDenied: micPermissionDenied ?? this.micPermissionDenied,
      locationPermissionDenied:
          locationPermissionDenied ?? this.locationPermissionDenied,
      needsInactivityAck: needsInactivityAck ?? this.needsInactivityAck,
      signatureDegraded: signatureDegraded ?? this.signatureDegraded,
      needsResumeConfirmation:
          needsResumeConfirmation ?? this.needsResumeConfirmation,
      endedByServer: endedByServer ?? this.endedByServer,
      serverEndedReason: clearServerEndedReason
          ? null
          : (serverEndedReason ?? this.serverEndedReason),
      queueExpiredNotice: queueExpiredNotice ?? this.queueExpiredNotice,
    );
  }
}

enum _PendingEndReconcileResult { none, closed, failed }

// State Notifier
class SOSNotifier extends StateNotifier<SOSState> {
  final SOSRepository _sosRepository;
  static final Logger _logger = Logger();

  SosStreamingService? _audioBroadcastService;
  bool _audioBroadcastPausedForVideo = false;
  Future<void> Function(String sessionId, String userId)?
      _activeVideoBroadcastStopper;

  void registerVideoBroadcastStopper(
    Future<void> Function(String sessionId, String userId) stopper,
  ) {
    _activeVideoBroadcastStopper = stopper;
  }

  void unregisterVideoBroadcastStopper(
    Future<void> Function(String sessionId, String userId) stopper,
  ) {
    if (identical(_activeVideoBroadcastStopper, stopper)) {
      _activeVideoBroadcastStopper = null;
    }
  }

  Timer? _timer;
  Timer? _heartbeatTimer;
  StreamSubscription? _locationSubscription;
  StreamSubscription<SOSSession?>? _ownSessionSubscription;
  Timer? _inactivityTimer;

  // Aegis Safety Signature: Kunci privat di memory guard & kunci publik Ed25519
  BigInt? _sosKeySlotId;
  String? _sosPublicKeyB64;

  // Akselerometer: track gerakan perangkat untuk inactivity check
  StreamSubscription? _accelerometerSubscription;
  double _lastAccelMagnitude = 0.0;
  static const double _movementThreshold =
      1.5; // m/s² — ambang batas gerakan bermakna
  bool _deviceIsMoving = false;

  // Offline Outbox Queue (SG-10): simpan SOS multi-slot saat tidak ada sinyal,
  // kirim otomatis via timer foreground maupun JobScheduler Android.
  static const String _pendingKey = SosTeardownCoordinator.pendingSosQueueKey;
  static const String pendingSosEndPrefKey = 'pending_sos_end_v1';
  static const MethodChannel _workChannel =
      MethodChannel('com.mekaar.mekaar_chat/call_intent');
  Timer? _flushTimer;
  Timer? _pendingEndRetryTimer;
  Future<void>? _pendingFlushOperation;
  int _cancelEpoch = 0;
  String? _activeQueueGeneration;
  final Set<String> _activeQueueGenerations = <String>{};
  int _heartbeatFailures = 0;
  late final Future<void> _initialization;
  final Ref? _ref;

  void _advanceCancelEpoch(int candidate) {
    if (candidate > _cancelEpoch) {
      _cancelEpoch = candidate;
    }
  }

  /// K11a: menyinkronkan epoch global notifier ke owner-epoch persisten pemilik
  /// aktif (tanpa pernah menurunkan epoch) sebelum stempel entri/payload.
  Future<int> _syncCancelEpochForOwner(String userId) async {
    final uid = userId.trim();
    if (uid.isEmpty) return _cancelEpoch;
    final ownerEpoch = await SosTeardownCoordinator.instance
        .readPersistedOwnerCancelEpoch(uid);
    _advanceCancelEpoch(ownerEpoch);
    return _cancelEpoch;
  }

  @visibleForTesting
  String? Function()? currentUserIdOverrideForTest;

  @visibleForTesting
  DateTime Function()? nowOverrideForTest;

  @visibleForTesting
  Future<void> Function(Map<String, dynamic> payload)?
      scheduleNativeOverrideForTest;

  @visibleForTesting
  Future<void> Function({
    String? userId,
    String? generation,
    Iterable<String>? generations,
    int? cancelEpoch,
  })? cancelNativeOverrideForTest;

  @visibleForTesting
  Future<void> Function({
    required String guardianId,
    required String sessionId,
    required bool gps,
    required bool mic,
    required bool video,
  })? onSendSosNotificationOverrideForTest;

  @visibleForTesting
  Future<void> Function({
    required String guardianId,
    required String sessionId,
    required String reason,
  })? onSendSosCancelledNotificationOverrideForTest;

  Future<void> Function({String? expectedUserId})? _onTeardownResetRef;

  @visibleForTesting
  SosStreamingService Function()? audioServiceFactoryForTest;

  @visibleForTesting
  Future<bool> clearPendingSosForTest({
    required String userId,
    required Iterable<String> generations,
    int? cancelEpoch,
  }) async {
    final epoch = cancelEpoch ?? await _syncCancelEpochForOwner(userId);
    return _clearPendingSOS(
      userId: userId,
      generations: generations,
      cancelEpoch: epoch,
    );
  }

  @visibleForTesting
  Future<bool> enqueuePendingSosForTest({
    required String userId,
    bool gps = true,
    bool mic = false,
    bool video = false,
    DateTime? pressedAt,
    int? startEpoch,
  }) async {
    final epoch = startEpoch ?? await _syncCancelEpochForOwner(userId);
    return _enqueuePendingSOS(
      gps,
      mic,
      video,
      pressedAt ?? _nowUtc(),
      userId: userId,
      startEpoch: epoch,
    );
  }

  @visibleForTesting
  Future<bool> startAudioOnlyBroadcastForTest({
    required String sessionId,
    required String ownerUserId,
    required int startEpoch,
    bool requireActiveState = true,
  }) {
    return _startAudioOnlyBroadcast(
      sessionId,
      ownerUserId: ownerUserId,
      startEpoch: startEpoch,
      requireActiveState: requireActiveState,
    );
  }

  @visibleForTesting
  int get cancelEpochForTest => _cancelEpoch;

  DateTime _nowUtc() => (nowOverrideForTest?.call() ?? DateTime.now()).toUtc();

  String? _resolveCurrentUserId() {
    if (currentUserIdOverrideForTest != null) {
      return currentUserIdOverrideForTest!.call();
    }
    if (_ref != null) {
      final uid = _ref.read(authProvider).user?.id;
      if (uid != null && uid.isNotEmpty) return uid;
    }
    if (SupabaseService.isInitialized) {
      return SupabaseService().currentUserId;
    }
    return null;
  }

  String _generateOpaqueId(String prefix) {
    final rng = math.Random.secure();
    final bytes = List<int>.generate(8, (_) => rng.nextInt(256));
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${prefix}_${_nowUtc().millisecondsSinceEpoch}_$hex';
  }

  /// Menentukan daftar penerima notifikasi SOS sesuai kebijakan 1A:
  /// - Guest (sesi aktif, bukan layar PIN): hanya guardian terlihat.
  /// - Master & layar PIN (`isPinLocked == true`): seluruh guardian.
  @visibleForTesting
  static List<String> resolveSosNotificationRecipients({
    required List<String> rawGuardians,
    required bool isGuestActive,
    required bool isPinLocked,
    required SessionVisibilityGate gate,
  }) {
    if (isGuestActive && !isPinLocked) {
      return gate.filterRecipientIds(rawGuardians);
    }
    return List<String>.from(rawGuardians);
  }

  SOSNotifier(this._sosRepository, [this._ref])
    : super(SOSState(status: SOSStatus.activating)) {
    _onTeardownResetRef = _handleExternalTeardownReset;
    SosTeardownCoordinator.instance
        .registerScopedNotifierReset(_onTeardownResetRef!);
    _initialization = _initialize();
  }

  Future<void> _handleExternalTeardownReset({String? expectedUserId}) async {
    final cleanUid = expectedUserId?.trim() ?? '';
    if (cleanUid.isEmpty) {
      // K3/K11: fail-closed jika tidak ada owner yang keluar.
      return;
    }
    final activeUid = state.activeSession?.userId ?? _resolveCurrentUserId();
    if (activeUid != null && activeUid.isNotEmpty && activeUid != cleanUid) {
      // K11 / P0 #2: jangan reset/bump epoch ketika akun berbeda sudah aktif.
      return;
    }
    ++_cancelEpoch;
    _activeQueueGeneration = null;
    _activeQueueGenerations.clear();
    _stopAllLocalTimersAndStreams();
    if (_sosKeySlotId != null) {
      unawaited(AegisMemoryGuardService.instance.zeroizeKey(_sosKeySlotId!));
      _sosKeySlotId = null;
      _sosPublicKeyB64 = null;
    }
    if (mounted) {
      state = SOSState();
    }
  }

  void _stopAllLocalTimersAndStreams() {
    _timer?.cancel();
    _timer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _heartbeatFailures = 0;
    _flushTimer?.cancel();
    _flushTimer = null;
    _pendingEndRetryTimer?.cancel();
    _pendingEndRetryTimer = null;
    _locationSubscription?.cancel();
    _locationSubscription = null;
    _ownSessionSubscription?.cancel();
    _ownSessionSubscription = null;
    _lastLocationPingAtUtc = null;
    _lastPingLat = null;
    _lastPingLng = null;
    _isLocationPingInFlight = false;
    _inactivityTimer?.cancel();
    _inactivityTimer = null;
    _inactivityPromptTimer?.cancel();
    _inactivityPromptTimer = null;
    _inactivityAutoEndTimer?.cancel();
    _inactivityAutoEndTimer = null;
    _accelerometerSubscription?.cancel();
    _accelerometerSubscription = null;
    _audioBroadcastPausedForVideo = false;
    unawaited(_stopAudioOnlyBroadcast());
  }

  Future<void> _persistTerminalNotice({
    required String userId,
    required bool endedByServer,
    required bool queueExpiredNotice,
    String? reason,
    String? message,
  }) async {
    if (userId.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        SosTeardownCoordinator.terminalNoticePrefKey,
        jsonEncode({
          'userId': userId,
          'endedByServer': endedByServer,
          'queueExpiredNotice': queueExpiredNotice,
          if (reason != null && reason.isNotEmpty) 'reason': reason,
          if (message != null && message.isNotEmpty) 'message': message,
        }),
      );
    } catch (_) {}
  }

  Future<void> _clearTerminalNotice() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(SosTeardownCoordinator.terminalNoticePrefKey);
    } catch (_) {}
  }

  Future<void> _restorePersistedTerminalNoticeIfAny() async {
    final activeUid = _resolveCurrentUserId();
    if (activeUid == null || activeUid.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      try {
        await prefs.reload();
      } catch (_) {}
      final raw = prefs.getString(SosTeardownCoordinator.terminalNoticePrefKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        await prefs.remove(SosTeardownCoordinator.terminalNoticePrefKey);
        return;
      }
      final noticeUid = (decoded['userId'] as String? ?? '').trim();
      if (noticeUid.isEmpty || noticeUid != activeUid) {
        return;
      }
      final endedByServer = decoded['endedByServer'] == true;
      final queueExpiredNotice = decoded['queueExpiredNotice'] == true;
      if (!endedByServer && !queueExpiredNotice) return;
      if (!mounted || state.status != SOSStatus.idle) return;
      state = SOSState(
        status: SOSStatus.idle,
        endedByServer: endedByServer,
        queueExpiredNotice: queueExpiredNotice,
        serverEndedReason: decoded['reason'] as String?,
        message: decoded['message'] as String?,
      );
    } catch (_) {}
  }

  Future<void> _initialize() async {
    // Zero-Leak Decoy Mode: jangan baca atau flush antrean SOS akun Master.
    if (LocalMessageDatabase.instance.isDecoy) {
      state = SOSState();
      return;
    }
    final restored = await _checkActiveSOS();
    if (!mounted || restored) return;

    state = SOSState();
    final initUid = _resolveCurrentUserId();
    final persistedEpoch = (initUid != null && initUid.isNotEmpty)
        ? await SosTeardownCoordinator.instance
              .readPersistedOwnerCancelEpoch(initUid)
        : await SosTeardownCoordinator.instance.readPersistedCancelEpoch();
    if (!mounted) return;
    _advanceCancelEpoch(persistedEpoch);
    final queued = await _tryFlushPendingSOS();
    if (!mounted) return;
    if (!queued && state.status == SOSStatus.idle && !state.endedByServer && !state.queueExpiredNotice) {
      await _restorePersistedTerminalNoticeIfAny();
    }
    if (!mounted) return;
    if (!queued && state.status == SOSStatus.activating) {
      state = SOSState();
    }
  }

  Future<bool> _scheduleNativeOfflineFlush({
    required String userId,
    required String generation,
    required int cancelEpoch,
    required String clientRequestId,
    required DateTime pressedAtUtc,
    required bool gps,
    required bool mic,
    required bool video,
    String? sosPublicKey,
  }) async {
    final pressedAtMs = pressedAtUtc.toUtc().millisecondsSinceEpoch;
    final expiresAtMs = pressedAtMs + sosQueueExpiryDuration.inMilliseconds;
    String supabaseUrl = const String.fromEnvironment('SUPABASE_URL');
    String supabaseAnonKey = const String.fromEnvironment('SUPABASE_ANON_KEY');
    final service = SupabaseService();
    if (SupabaseService.isInitialized) {
      try {
        final restUrl = service.client.rest.url;
        if (restUrl.isNotEmpty) {
          supabaseUrl = restUrl.replaceFirst(RegExp(r'/rest/v1/?$'), '');
        }
        final headerKey = service.client.rest.headers['apikey']?.trim();
        if (headerKey != null && headerKey.isNotEmpty) {
          supabaseAnonKey = headerKey;
        }
      } catch (_) {}
    }
    final session =
        SupabaseService.isInitialized ? service.client.auth.currentSession : null;
    final payload = <String, dynamic>{
      'supabaseUrl': supabaseUrl,
      'anonKey': supabaseAnonKey,
      'userId': userId,
      'generation': generation,
      'cancelEpoch': cancelEpoch,
      'clientRequestId': clientRequestId,
      'pressedAtMs': pressedAtMs,
      'expiresAtMs': expiresAtMs,
      'accessToken': session?.accessToken ?? '',
      'refreshToken': session?.refreshToken ?? '',
      'gps': gps,
      'mic': mic,
      'video': video,
      'sosPublicKey': sosPublicKey ?? '',
    };

    if (scheduleNativeOverrideForTest != null) {
      try {
        await scheduleNativeOverrideForTest!(payload);
        return true;
      } catch (e) {
        _logger.w('scheduleSosOfflineFlush override gagal: $e');
        return false;
      }
    }
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return true;
    try {
      final res =
          await _workChannel.invokeMethod<dynamic>('scheduleSosOfflineFlush', payload);
      if (res is Map) {
        final scheduled = res['scheduled'] == true;
        final persisted = res['persisted'] != false;
        if (!scheduled || !persisted) {
          _logger.w('scheduleSosOfflineFlush tidak sempurna: $res');
          return false;
        }
        return true;
      }
      return res == true;
    } catch (e) {
      _logger.w('scheduleSosOfflineFlush gagal: $e');
      return false;
    }
  }

  Future<void> _cancelNativeOfflineFlush({
    String? userId,
    String? generation,
    Iterable<String>? generations,
    int? cancelEpoch,
  }) async {
    final genList = <String>{
      if (generation != null && generation.isNotEmpty) generation,
      if (generations != null)
        ...generations.map((g) => g.trim()).where((g) => g.isNotEmpty),
    }.toList(growable: false);
    if (cancelNativeOverrideForTest != null) {
      try {
        await cancelNativeOverrideForTest!(
          userId: userId,
          generation: generation,
          generations: genList.isEmpty ? null : genList,
          cancelEpoch: cancelEpoch,
        );
      } catch (_) {}
      return;
    }
    await SosTeardownCoordinator.instance.cancelNativeOfflineFlush(
      userId: userId,
      generation: generation,
      generations: genList.isEmpty ? null : genList,
      cancelEpoch: cancelEpoch,
    );
  }

  /// K5 / P0 #3: Read-only! Tidak pernah menghapus entri akun lain atau entri legacy.
  Future<List<Map<String, dynamic>>> _loadValidOwnedQueueEntries(
    SharedPreferences prefs, {
    required String activeUserId,
  }) async {
    try {
      await prefs.reload();
    } catch (_) {}
    final rawList = prefs.getStringList(_pendingKey) ?? const <String>[];
    if (rawList.isEmpty) return const [];

    final valid = <Map<String, dynamic>>[];
    for (final raw in rawList) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! Map<String, dynamic>) continue;
        final entryOwner = (decoded['userId'] as String? ?? '').trim();
        if (entryOwner.isEmpty || entryOwner != activeUserId) continue;
        valid.add(decoded);
      } catch (_) {
        // Jangan tulis penghapusan di fungsi read-only.
      }
    }
    return valid;
  }

  DateTime? _earliestPressedAt(List<Map<String, dynamic>> entries) {
    DateTime? earliest;
    for (final e in entries) {
      final raw = e['pressed_at'] as String?;
      if (raw == null || raw.isEmpty) continue;
      final parsed = DateTime.tryParse(raw)?.toUtc();
      if (parsed == null) continue;
      if (earliest == null || parsed.isBefore(earliest)) {
        earliest = parsed;
      }
    }
    return earliest;
  }

  // Simpan payload SOS ke antrean multi-slot lokal (SharedPreferences) secara terserialisasi (K6).
  Future<bool> _enqueuePendingSOS(
    bool gps,
    bool mic,
    bool video,
    DateTime pressedAt, {
    required String userId,
    int? startEpoch,
    String? sosPublicKey,
    String? clientRequestId,
  }) async {
    try {
      final activeUid = _resolveCurrentUserId();
      if (userId.isEmpty || activeUid != userId) return false;
      final ownerEpoch = await SosTeardownCoordinator.instance
          .readPersistedOwnerCancelEpoch(userId);
      final effectiveEpoch = startEpoch ?? math.max(_cancelEpoch, ownerEpoch);
      if (startEpoch == null) {
        _advanceCancelEpoch(effectiveEpoch);
      } else if (startEpoch < ownerEpoch || startEpoch != _cancelEpoch) {
        _advanceCancelEpoch(ownerEpoch);
        return false;
      }
      if (_resolveCurrentUserId() != userId || effectiveEpoch != _cancelEpoch) {
        return false;
      }

      final generation = _generateOpaqueId('sos_gen');
      final reqId = (clientRequestId != null && clientRequestId.isNotEmpty)
          ? clientRequestId
          : _generateOpaqueId('sos_req');
      final pressedUtc = pressedAt.toUtc();
      final entryJson = jsonEncode({
        'userId': userId,
        'generation': generation,
        'cancelEpoch': effectiveEpoch,
        'client_request_id': reqId,
        'gps': gps,
        'mic': mic,
        'video': video,
        'pressed_at': pressedUtc.toIso8601String(),
        if (sosPublicKey != null && sosPublicKey.isNotEmpty)
          'sos_public_key': sosPublicKey,
      });

      final writeOutcome = await SosTeardownCoordinator.instance.withQueueLock<
          ({bool saved, List<Map<String, dynamic>> ownerEntries})>(() async {
        final prefs = await SharedPreferences.getInstance();
        try {
          await prefs.reload();
        } catch (_) {}
        if (effectiveEpoch != _cancelEpoch ||
            _resolveCurrentUserId() != userId) {
          return (saved: false, ownerEntries: const <Map<String, dynamic>>[]);
        }

        final rawAll = prefs.getStringList(_pendingKey) ?? const <String>[];
        final preservedOtherAndLegacy = <String>[];
        final ownerRawEntries = <String>[];
        for (final raw in rawAll) {
          try {
            final decoded = jsonDecode(raw);
            if (decoded is Map<String, dynamic>) {
              final entryOwner = (decoded['userId'] as String? ?? '').trim();
              if (entryOwner == userId) {
                ownerRawEntries.add(raw);
                continue;
              }
            }
          } catch (_) {}
          preservedOtherAndLegacy.add(raw);
        }

        final updatedOwnerQueue = appendPendingSosPayload(
          ownerRawEntries,
          entryJson,
        );
        final mergedQueue = <String>[
          ...preservedOtherAndLegacy,
          ...updatedOwnerQueue,
        ];
        final saved = await prefs.setStringList(_pendingKey, mergedQueue);
        final parsedOwner = updatedOwnerQueue
            .map((raw) => jsonDecode(raw) as Map<String, dynamic>)
            .toList(growable: false);
        return (saved: saved, ownerEntries: parsedOwner);
      });

      if (!writeOutcome.saved) return false;
      if (effectiveEpoch != _cancelEpoch || _resolveCurrentUserId() != userId) {
        await _clearPendingSOS(
          userId: userId,
          generation: generation,
          cancelEpoch: effectiveEpoch,
        );
        return false;
      }

      _activeQueueGeneration = generation;
      _activeQueueGenerations.add(generation);
      final parsedEntries = writeOutcome.ownerEntries;
      final earliestPressed = _earliestPressedAt(parsedEntries) ?? pressedUtc;
      final firstPub = parsedEntries
          .map((e) => (e['sos_public_key'] as String? ?? '').trim())
          .firstWhere((s) => s.isNotEmpty, orElse: () => sosPublicKey ?? '');
      final firstReqId = parsedEntries
          .map((e) => (e['client_request_id'] as String? ?? '').trim())
          .firstWhere((s) => s.isNotEmpty, orElse: () => reqId);
      final scheduled = await _scheduleNativeOfflineFlush(
        userId: userId,
        generation: generation,
        cancelEpoch: effectiveEpoch,
        clientRequestId: firstReqId,
        pressedAtUtc: earliestPressed,
        gps: parsedEntries.any((e) => e['gps'] == true),
        mic: parsedEntries.any((e) => e['mic'] == true),
        video: parsedEntries.any((e) => e['video'] == true),
        sosPublicKey: firstPub.isNotEmpty ? firstPub : null,
      );
      if (effectiveEpoch != _cancelEpoch || _resolveCurrentUserId() != userId) {
        await _clearPendingSOS(
          userId: userId,
          generation: generation,
          cancelEpoch: effectiveEpoch,
        );
        return false;
      }
      if (!scheduled) {
        _logger.w(
          'Antrean SOS tersimpan lokal, namun penjadwalan native background belum berhasil.',
        );
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<List<Map<String, dynamic>>> _filterOutTombstonedEntries(
    SharedPreferences prefs,
    List<Map<String, dynamic>> entries, {
    required String activeUserId,
  }) async {
    if (entries.isEmpty) return const [];
    return SosTeardownCoordinator.instance.withQueueLock(() async {
      final persistedEpoch = await SosTeardownCoordinator.instance
          .readPersistedOwnerCancelEpoch(activeUserId, prefs: prefs);
      final cancelledGens = (prefs.getStringList(
                SosTeardownCoordinator.cancelledGenerationsPrefKey,
              ) ??
              const <String>[])
          .toSet();
      final kept = <Map<String, dynamic>>[];
      final droppedGens = <String>{};
      for (final entry in entries) {
        final gen = (entry['generation'] as String? ?? '').trim();
        final rawEpoch = entry['cancelEpoch'];
        final entryEpoch = rawEpoch is num ? rawEpoch.toInt() : null;
        final tombstoned = (gen.isNotEmpty && cancelledGens.contains(gen)) ||
            (entryEpoch != null && entryEpoch < persistedEpoch);
        if (tombstoned) {
          if (gen.isNotEmpty) droppedGens.add(gen);
        } else {
          kept.add(entry);
        }
      }
      if (droppedGens.isNotEmpty) {
        try {
          await prefs.reload();
        } catch (_) {}
        final rawAll = prefs.getStringList(_pendingKey) ?? const <String>[];
        final preserved = <String>[];
        for (final raw in rawAll) {
          bool drop = false;
          try {
            final decoded = jsonDecode(raw);
            if (decoded is Map<String, dynamic>) {
              final entryOwner = (decoded['userId'] as String? ?? '').trim();
              final entryGen = (decoded['generation'] as String? ?? '').trim();
              if (entryOwner == activeUserId &&
                  droppedGens.contains(entryGen)) {
                drop = true;
              }
            }
          } catch (_) {}
          if (!drop) preserved.add(raw);
        }
        if (preserved.isEmpty) {
          await prefs.remove(_pendingKey);
        } else {
          await prefs.setStringList(_pendingKey, preserved);
        }
      }
      return kept;
    });
  }

  Set<String> _extractGenerations(List<Map<String, dynamic>> entries) {
    return entries
        .map((e) => (e['generation'] as String? ?? '').trim())
        .where((g) => g.isNotEmpty)
        .toSet();
  }

  /// K2 / K6 / P0 #1 & #3: Hanya menghapus target generasi eksplisit milik `userId`.
  /// Tidak pernah menghapus antrean akun lain, entri legacy, atau generasi baru
  /// milik owner yang sama yang tidak masuk dalam `targetGenerations`.
  Future<bool> _clearPendingSOS({
    String? userId,
    String? generation,
    Iterable<String>? generations,
    int? cancelEpoch,
  }) async {
    final scopedUserId = (userId ?? '').trim();
    final targetGenerations = <String>{
      if (generation != null && generation.isNotEmpty) generation.trim(),
      if (generations != null)
        ...generations.map((g) => g.trim()).where((g) => g.isNotEmpty),
    };
    if (scopedUserId.isEmpty || targetGenerations.isEmpty) {
      // K2: fail-closed — tidak ada clear owner-tanpa-generasi atau global.
      return false;
    }

    try {
      final removed = await SosTeardownCoordinator.instance.withQueueLock(
        () async {
          final prefs = await SharedPreferences.getInstance();
          try {
            await prefs.reload();
          } catch (_) {}
          final rawList = prefs.getStringList(_pendingKey) ?? const <String>[];
          final kept = <String>[];
          for (final raw in rawList) {
            bool shouldDrop = false;
            try {
              final decoded = jsonDecode(raw);
              if (decoded is Map<String, dynamic>) {
                final entryOwner = (decoded['userId'] as String? ?? '').trim();
                final entryGen = (decoded['generation'] as String? ?? '').trim();
                if (entryOwner == scopedUserId &&
                    targetGenerations.contains(entryGen)) {
                  shouldDrop = true;
                }
              }
            } catch (_) {
              // Pertahankan entri yang tidak terbukti milik (scopedUserId, targetGenerations).
            }
            if (!shouldDrop) {
              kept.add(raw);
            }
          }
          final ok = kept.isEmpty
              ? await prefs.remove(_pendingKey)
              : await prefs.setStringList(_pendingKey, kept);
          await SosTeardownCoordinator.instance.recordCancelledGenerations(
            generations: targetGenerations,
            prefs: prefs,
          );
          return ok;
        },
      );
      _activeQueueGenerations.removeAll(targetGenerations);
      if (_activeQueueGeneration != null &&
          targetGenerations.contains(_activeQueueGeneration)) {
        _activeQueueGeneration =
            _activeQueueGenerations.isEmpty ? null : _activeQueueGenerations.last;
      }
      await _cancelNativeOfflineFlush(
        userId: scopedUserId,
        generation: generation,
        generations: targetGenerations,
        cancelEpoch: cancelEpoch,
      );
      return removed;
    } catch (_) {
      return false;
    }
  }

  // Coba kirim ulang SOS yang tertunda saat sinyal kembali.
  Future<bool> _tryFlushPendingSOS() async {
    if (LocalMessageDatabase.instance.isDecoy) return false;
    if (state.status == SOSStatus.active ||
        state.status == SOSStatus.activating ||
        state.status == SOSStatus.ending) {
      return false;
    }
    final activeUid = _resolveCurrentUserId();
    if (activeUid == null || activeUid.isEmpty) return false;

    try {
      final prefs = await SharedPreferences.getInstance();
      final ownedEntries = await _loadValidOwnedQueueEntries(
        prefs,
        activeUserId: activeUid,
      );
      final entries = await _filterOutTombstonedEntries(
        prefs,
        ownedEntries,
        activeUserId: activeUid,
      );
      if (entries.isEmpty) return false;

      final allGenerations = _extractGenerations(entries);
      final earliestPressed = _earliestPressedAt(entries);
      if (earliestPressed == null ||
          _nowUtc().difference(earliestPressed) > sosQueueExpiryDuration) {
        final nextEpoch = await SosTeardownCoordinator.instance
            .bumpOwnerCancelEpochAndRecordTombstones(
              userId: activeUid,
              generations: allGenerations,
              prefs: prefs,
            );
        _advanceCancelEpoch(nextEpoch);
        if (allGenerations.isNotEmpty) {
          await _clearPendingSOS(
            userId: activeUid,
            generations: allGenerations,
            cancelEpoch: nextEpoch,
          );
        }
        const expiredMsg =
            'Permintaan SOS tertunda sudah kedaluwarsa (> 30 menit) dan tidak dikirim.';
        await _persistTerminalNotice(
          userId: activeUid,
          endedByServer: false,
          queueExpiredNotice: true,
          message: expiredMsg,
        );
        if (mounted && _resolveCurrentUserId() == activeUid) {
          state = SOSState(
            status: SOSStatus.idle,
            queueExpiredNotice: true,
            message: expiredMsg,
          );
        }
        return false;
      }

      if (state.status == SOSStatus.active ||
          state.status == SOSStatus.activating ||
          state.status == SOSStatus.ending) {
        return false;
      }

      _activeQueueGenerations
        ..clear()
        ..addAll(allGenerations);
      _activeQueueGeneration = entries.last['generation'] as String?;
      state = state.copyWith(
        status: SOSStatus.queuedOffline,
        queueExpiredNotice: false,
        endedByServer: false,
        clearServerEndedReason: true,
        message:
            'SOS tersimpan di perangkat dan akan dikirim saat koneksi tersedia.',
        clearActiveSession: true,
      );
      _schedulePendingFlush();
      return true;
    } catch (_) {
      _schedulePendingFlush();
      return false;
    }
  }

  void _schedulePendingFlush() {
    _flushTimer ??= Timer.periodic(const Duration(seconds: 15), (_) async {
      if (state.status != SOSStatus.queuedOffline ||
          _pendingFlushOperation != null) {
        return;
      }

      final operation = _flushPendingSOS();
      _pendingFlushOperation = operation;
      await operation;
      if (identical(_pendingFlushOperation, operation)) {
        _pendingFlushOperation = null;
      }
    });
  }

  @visibleForTesting
  Future<void> flushPendingSosNowForTest() async {
    final operation = _flushPendingSOS();
    _pendingFlushOperation = operation;
    await operation;
    if (identical(_pendingFlushOperation, operation)) {
      _pendingFlushOperation = null;
    }
  }

  Future<bool> _persistPendingEnd({
    required String userId,
    required String sessionId,
    required String reason,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return await prefs.setString(
        pendingSosEndPrefKey,
        jsonEncode({
          'userId': userId,
          'sessionId': sessionId,
          'reason': reason,
        }),
      );
    } catch (_) {
      return false;
    }
  }

  Future<void> _clearPendingEnd() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(pendingSosEndPrefKey);
    } catch (_) {}
  }

  Future<_PendingEndReconcileResult> _reconcilePendingEndIfAny(
    SOSSession active,
  ) async {
    String pendingUid;
    String pendingSessionId;
    String reason;
    try {
      final prefs = await SharedPreferences.getInstance();
      try {
        await prefs.reload();
      } catch (_) {}
      final raw = prefs.getString(pendingSosEndPrefKey);
      if (raw == null || raw.isEmpty) {
        return _PendingEndReconcileResult.none;
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        // P1-11: fail-closed jika pending_sos_end_v1 korup — jangan resume SOS.
        return _PendingEndReconcileResult.failed;
      }
      pendingUid = (decoded['userId'] as String? ?? '').trim();
      pendingSessionId = (decoded['sessionId'] as String? ?? '').trim();
      reason = (decoded['reason'] as String? ?? 'manual').trim();
      if (pendingUid.isEmpty || pendingSessionId.isEmpty) {
        return _PendingEndReconcileResult.failed;
      }
    } catch (_) {
      // P1-11: JSON korup / error baca prefs saat reconcile -> fail-closed.
      return _PendingEndReconcileResult.failed;
    }

    if (pendingUid != active.userId || pendingSessionId != active.id) {
      return _PendingEndReconcileResult.none;
    }

    try {
      final ended = await _sosRepository.endSession(
        active.id,
        reason: reason.isNotEmpty ? reason : 'manual',
      );
      if (ended) {
        await _clearPendingEnd();
        return _PendingEndReconcileResult.closed;
      }
      final latest = await _sosRepository.getSessionById(active.id);
      if (latest != null && latest['status'] != 'active') {
        await _clearPendingEnd();
        return _PendingEndReconcileResult.closed;
      }
      return _PendingEndReconcileResult.failed;
    } catch (_) {
      return _PendingEndReconcileResult.failed;
    }
  }

  void _startPendingEndRetryTimer(SOSSession active) {
    _pendingEndRetryTimer?.cancel();
    final startEpoch = _cancelEpoch;
    _pendingEndRetryTimer = Timer.periodic(const Duration(seconds: 30), (_) async {
      if (!mounted ||
          _cancelEpoch != startEpoch ||
          state.activeSession?.id != active.id ||
          _resolveCurrentUserId() != active.userId) {
        _pendingEndRetryTimer?.cancel();
        _pendingEndRetryTimer = null;
        return;
      }
      final res = await _reconcilePendingEndIfAny(active);
      if (!mounted ||
          _cancelEpoch != startEpoch ||
          _resolveCurrentUserId() != active.userId) {
        return;
      }
      if (res == _PendingEndReconcileResult.closed) {
        _pendingEndRetryTimer?.cancel();
        _pendingEndRetryTimer = null;
        _stopAllLocalTimersAndStreams();
        if (_sosKeySlotId != null) {
          unawaited(AegisMemoryGuardService.instance.zeroizeKey(_sosKeySlotId!));
          _sosKeySlotId = null;
          _sosPublicKeyB64 = null;
        }
        state = SOSState();
      }
    });
  }

  Future<void> _autoEndCancelledSession(SOSSession session) async {
    final entryEpoch = _cancelEpoch;
    bool isStillSameOwner() =>
        mounted &&
        _cancelEpoch == entryEpoch &&
        _resolveCurrentUserId() == session.userId;

    void cleanupForExitedOwner() {
      // Jangan sentuh state/timer/kunci jika sesi aktif pengguna lain sudah berjalan.
      final activeNow = state.activeSession;
      if (activeNow != null &&
          state.status == SOSStatus.active &&
          activeNow.userId != session.userId) {
        return;
      }
      _stopAllLocalTimersAndStreams();
      if (_sosKeySlotId != null) {
        unawaited(AegisMemoryGuardService.instance.zeroizeKey(_sosKeySlotId!));
        _sosKeySlotId = null;
        _sosPublicKeyB64 = null;
      }
      if (mounted && _resolveCurrentUserId() != session.userId) {
        state = SOSState();
      }
    }

    bool endedOnServer = false;
    Object? endErr;
    try {
      endedOnServer = await _sosRepository.endSession(
        session.id,
        reason: 'cancelled_after_dispatch',
      );
    } catch (e) {
      endErr = e;
    }

    // P1-8: Jika pengguna sudah logout/ganti akun/teardown di tengah await,
    // jangan pernah hidupkan stream/timer atau state aktif akun lama.
    if (!isStillSameOwner()) {
      cleanupForExitedOwner();
      return;
    }

    if (endErr != null) {
      await _persistPendingEnd(
        userId: session.userId,
        sessionId: session.id,
        reason: 'cancelled_after_dispatch',
      );
      if (!isStillSameOwner()) {
        cleanupForExitedOwner();
        return;
      }
      state = SOSState(
        status: SOSStatus.active,
        activeSession: session,
        signatureDegraded: _isSignatureDegradedForSession(session),
        message:
            'SOS terlanjur terkirim dan gagal dibatalkan di server. Akhiri Mode Darurat lagi saat online.',
      );
      _startSessionTimers(session.id);
      _startHeartbeatTimer(session.id);
      _startSessionStatusListener(session.id);
      if (session.gpsEnabled) _startLocationStreaming(session.id);
      _startAccelerometerWatch();
      return;
    }

    if (!endedOnServer) {
      // P1-8: CAS gagal — cek status aktual server sebelum mengklaim sudah selesai.
      Map<String, dynamic>? latest;
      try {
        latest = await _sosRepository.getSessionById(session.id);
      } catch (_) {}
      if (!isStillSameOwner()) {
        cleanupForExitedOwner();
        return;
      }
      if (latest == null || latest['status'] == 'active') {
        await _persistPendingEnd(
          userId: session.userId,
          sessionId: session.id,
          reason: 'cancelled_after_dispatch',
        );
        if (!isStillSameOwner()) {
          cleanupForExitedOwner();
          return;
        }
        state = SOSState(
          status: SOSStatus.active,
          activeSession: session,
          signatureDegraded: _isSignatureDegradedForSession(session),
          message:
              'SOS terlanjur terkirim dan pembatalan belum terkonfirmasi di server. Akhiri Mode Darurat lagi.',
        );
        _startSessionTimers(session.id);
        _startHeartbeatTimer(session.id);
        _startSessionStatusListener(session.id);
        if (session.gpsEnabled) _startLocationStreaming(session.id);
        _startAccelerometerWatch();
        return;
      }
    } else {
      await _notifyGuardiansCancelled(
        sessionId: session.id,
        reason: 'cancelled_after_dispatch',
      );
      if (!isStillSameOwner()) {
        cleanupForExitedOwner();
        return;
      }
    }

    await _clearPendingEnd();
    if (!isStillSameOwner()) {
      cleanupForExitedOwner();
      return;
    }
    _stopAllLocalTimersAndStreams();
    if (_sosKeySlotId != null) {
      unawaited(AegisMemoryGuardService.instance.zeroizeKey(_sosKeySlotId!));
      _sosKeySlotId = null;
      _sosPublicKeyB64 = null;
    }
    if (mounted && _cancelEpoch == entryEpoch) {
      state = SOSState();
    }
  }

  Future<void> _notifyGuardiansCancelled({
    required String sessionId,
    required String reason,
  }) async {
    try {
      final rawGuardians = await _sosRepository.getMyActiveGuardians();
      final ref = _ref;
      final authState = ref?.read(authProvider);
      final guardians = (ref != null && authState != null)
          ? resolveSosNotificationRecipients(
              rawGuardians: rawGuardians,
              isGuestActive: authState.isGuestActive,
              isPinLocked: authState.isPinLocked,
              gate: ref.read(sessionVisibilityGateProvider),
            )
          : rawGuardians;
      for (final guardian in guardians) {
        if (onSendSosCancelledNotificationOverrideForTest != null) {
          await onSendSosCancelledNotificationOverrideForTest!(
            guardianId: guardian,
            sessionId: sessionId,
            reason: reason,
          );
        } else {
          await NotificationService.sendSOSCancelledNotification(
            guardianId: guardian,
            sessionId: sessionId,
            reason: reason,
          );
        }
      }
    } catch (e) {
      _logger.e('Gagal mengirim notifikasi pembatalan SOS ke guardian', error: e);
    }
  }

  Future<void> _flushPendingSOS() async {
    if (LocalMessageDatabase.instance.isDecoy) return;
    final activeUid = _resolveCurrentUserId();
    if (activeUid == null || activeUid.isEmpty) {
      _flushTimer?.cancel();
      _flushTimer = null;
      state = SOSState();
      return;
    }
    final startEpoch = await _syncCancelEpochForOwner(activeUid);
    if (_resolveCurrentUserId() != activeUid) return;

    String? generation;
    Set<String> allGenerations = const <String>{};
    try {
      final prefs = await SharedPreferences.getInstance();
      final ownedEntries = await _loadValidOwnedQueueEntries(
        prefs,
        activeUserId: activeUid,
      );
      final parsedEntries = await _filterOutTombstonedEntries(
        prefs,
        ownedEntries,
        activeUserId: activeUid,
      );
      if (parsedEntries.isEmpty) {
        _flushTimer?.cancel();
        _flushTimer = null;
        if (state.status == SOSStatus.queuedOffline) {
          state = SOSState();
        }
        return;
      }

      allGenerations = _extractGenerations(parsedEntries);
      final earliestPressed = _earliestPressedAt(parsedEntries);
      generation = parsedEntries.last['generation'] as String?;
      if (earliestPressed == null ||
          _nowUtc().difference(earliestPressed) > sosQueueExpiryDuration) {
        final nextEpoch = await SosTeardownCoordinator.instance
            .bumpOwnerCancelEpochAndRecordTombstones(
              userId: activeUid,
              generations: allGenerations,
              prefs: prefs,
            );
        _advanceCancelEpoch(nextEpoch);
        if (allGenerations.isNotEmpty) {
          await _clearPendingSOS(
            userId: activeUid,
            generations: allGenerations,
            cancelEpoch: nextEpoch,
          );
        }
        _flushTimer?.cancel();
        _flushTimer = null;
        const expiredMsg =
            'Permintaan SOS tertunda sudah kedaluwarsa (> 30 menit) dan tidak dikirim.';
        await _persistTerminalNotice(
          userId: activeUid,
          endedByServer: false,
          queueExpiredNotice: true,
          message: expiredMsg,
        );
        state = SOSState(
          status: SOSStatus.idle,
          queueExpiredNotice: true,
          message: expiredMsg,
        );
        return;
      }

      var anyTombstoned = false;
      for (final g in allGenerations) {
        if (await SosTeardownCoordinator.instance.isCancelledTombstone(
          userId: activeUid,
          generation: g,
          prefs: prefs,
        )) {
          anyTombstoned = true;
          break;
        }
      }
      if (anyTombstoned ||
          startEpoch != _cancelEpoch ||
          _resolveCurrentUserId() != activeUid) {
        if (allGenerations.isNotEmpty) {
          await _clearPendingSOS(
            userId: activeUid,
            generations: allGenerations,
            cancelEpoch: startEpoch,
          );
        }
        _flushTimer?.cancel();
        _flushTimer = null;
        if (state.status == SOSStatus.queuedOffline) {
          state = SOSState();
        }
        return;
      }

      final gps = parsedEntries.any((e) => e['gps'] == true);
      final mic = parsedEntries.any((e) => e['mic'] == true);
      final video = parsedEntries.any((e) => e['video'] == true);
      final queuedPubKey = parsedEntries
          .map((e) => (e['sos_public_key'] as String? ?? '').trim())
          .firstWhere((s) => s.isNotEmpty, orElse: () => '');
      final queuedReqId = parsedEntries
          .map((e) => (e['client_request_id'] as String? ?? '').trim())
          .firstWhere((s) => s.isNotEmpty, orElse: () => '');

      final session = await _sosRepository.startSOS(
        gps: gps,
        mic: mic,
        video: video,
        sosPublicKey: queuedPubKey.isNotEmpty ? queuedPubKey : null,
        clientRequestId: queuedReqId.isNotEmpty ? queuedReqId : null,
        pressedAt: earliestPressed,
      );

      // Cek batal / ganti akun sesudah await RPC `start_sos`.
      if (state.status != SOSStatus.queuedOffline ||
          startEpoch != _cancelEpoch ||
          _resolveCurrentUserId() != activeUid) {
        await _autoEndCancelledSession(session);
        return;
      }

      final saved = allGenerations.isEmpty
          ? true
          : await _clearPendingSOS(
              userId: activeUid,
              generations: allGenerations,
              cancelEpoch: startEpoch,
            );
      // P1-2: Tolak sesi terminal yang dikembalikan RPC start_sos.
      if (session.status != 'active') {
        _flushTimer?.cancel();
        _flushTimer = null;
        const msg = 'Sesi SOS sudah berakhir di server.';
        final reason = session.endedReason ?? session.status;
        await _persistTerminalNotice(
          userId: activeUid,
          endedByServer: true,
          queueExpiredNotice: false,
          reason: reason,
          message: msg,
        );
        state = SOSState(
          status: SOSStatus.idle,
          endedByServer: true,
          serverEndedReason: reason,
          message: msg,
        );
        return;
      }
      if (!saved) {
        await _autoEndCancelledSession(session);
        return;
      }

      _flushTimer?.cancel();
      _flushTimer = null;
      await _confirmActiveSession(
        session,
        gps: gps,
        mic: mic,
        video: video,
        signatureDegraded: _isSignatureDegradedForSession(session),
        startEpoch: startEpoch,
        ownerUserId: activeUid,
      );
    } catch (e) {
      final errText = e.toString();
      if (errText.contains('SOS_REQUEST_EXPIRED')) {
        await _clearPendingSOS(
          userId: activeUid,
          generation: generation,
          generations: allGenerations,
          cancelEpoch: startEpoch,
        );
        _flushTimer?.cancel();
        _flushTimer = null;
        const expiredMsg =
            'Permintaan SOS tertunda sudah kedaluwarsa (> 30 menit) dan tidak dikirim.';
        await _persistTerminalNotice(
          userId: activeUid,
          endedByServer: false,
          queueExpiredNotice: true,
          message: expiredMsg,
        );
        state = SOSState(
          status: SOSStatus.idle,
          queueExpiredNotice: true,
          message: expiredMsg,
        );
        return;
      }
      if (errText.contains('SOS_REQUEST_ALREADY_TERMINAL')) {
        await _clearPendingSOS(
          userId: activeUid,
          generation: generation,
          generations: allGenerations,
          cancelEpoch: startEpoch,
        );
        _flushTimer?.cancel();
        _flushTimer = null;
        const termMsg = 'Permintaan SOS ini sudah pernah berakhir di server.';
        await _persistTerminalNotice(
          userId: activeUid,
          endedByServer: true,
          queueExpiredNotice: false,
          reason: 'ended',
          message: termMsg,
        );
        state = SOSState(
          status: SOSStatus.idle,
          endedByServer: true,
          serverEndedReason: 'ended',
          message: termMsg,
        );
        return;
      }
      _logger.w('_flushPendingSOS: gagal memproses antrean SOS tertunda: $e');
      // Tetap queued; timer akan mencoba lagi saat koneksi tersedia.
    }
  }

  /// Keputusan §6: bila sesi memiliki `sos_public_key` ter-pin namun RAM tidak
  /// memiliki kunci privat yang cocok (mis. pasca-restart / flush native), wajib
  /// degraded eksplisit dan dilarang menandatangani dengan keypair RAM berbeda.
  bool _isSignatureDegradedForSession(SOSSession session) {
    final pinned = session.sosPublicKey?.trim();
    if (pinned == null || pinned.isEmpty) {
      return _sosKeySlotId == null ||
          _sosPublicKeyB64 == null ||
          _sosPublicKeyB64!.isEmpty;
    }
    if (_sosKeySlotId == null || _sosPublicKeyB64 != pinned) {
      if (_sosKeySlotId != null) {
        unawaited(AegisMemoryGuardService.instance.zeroizeKey(_sosKeySlotId!));
      }
      _sosKeySlotId = null;
      _sosPublicKeyB64 = null;
      return true;
    }
    return false;
  }

  Future<bool> _checkActiveSOS() async {
    final entryEpoch = _cancelEpoch;
    final entryUid = _resolveCurrentUserId();
    bool isStillValid() =>
        mounted &&
        _cancelEpoch == entryEpoch &&
        (entryUid == null || _resolveCurrentUserId() == entryUid);
    try {
      final active = await _sosRepository.getActiveSOS();
      if (!isStillValid()) return false;
      if (active != null) {
        _flushTimer?.cancel();
        _flushTimer = null;
        // Bersihkan seluruh generasi antrean offline milik sesi aktif hanya bila ada.
        try {
          final prefs = await SharedPreferences.getInstance();
          final ownedEntries = await _loadValidOwnedQueueEntries(
            prefs,
            activeUserId: active.userId,
          );
          final gens = _extractGenerations(ownedEntries);
          if (gens.isNotEmpty) {
            final activeOwnerEpoch = await SosTeardownCoordinator.instance
                .readPersistedOwnerCancelEpoch(active.userId);
            await _clearPendingSOS(
              userId: active.userId,
              generations: gens,
              cancelEpoch: activeOwnerEpoch,
            );
          }
        } catch (_) {}
        if (!isStillValid()) return false;
        // P1-11: Jika sesi aktif ini sebelumnya sudah dibatalkan saat offline,
        // selesaikan penutupan di server alih-alih me-resume SOS.
        final reconcileResult = await _reconcilePendingEndIfAny(active);
        if (!isStillValid()) return false;
        if (reconcileResult == _PendingEndReconcileResult.closed) {
          if (mounted) state = SOSState();
          return false;
        }
        if (reconcileResult == _PendingEndReconcileResult.failed) {
          // Jangan resume GPS/audio/video/akselerometer/heartbeat untuk SOS
          // yang pembatalannya gagal disinkronkan; biarkan pending_sos_end_v1 tersimpan.
          if (mounted) {
            state = SOSState(
              status: SOSStatus.active,
              activeSession: active,
              needsResumeConfirmation: false,
              signatureDegraded: _isSignatureDegradedForSession(active),
              isGpsStreaming: false,
              isAudioStreaming: false,
              isVideoStreaming: false,
              message:
                  'Pembatalan SOS tertunda gagal disinkronkan ke server. Tekan Akhiri Mode Darurat lagi saat koneksi stabil.',
            );
            _startSessionStatusListener(active.id);
            _startPendingEndRetryTimer(active);
          }
          return true;
        }
        if (shouldRequireSosResumeConfirmation(
          startedAt: active.startedAt,
          now: _nowUtc(),
        )) {
          // P1-9: Tetap evaluasi degraded & jalankan heartbeat + listener status
          // saat menunggu konfirmasi agar sesi tidak mati diam-diam di server.
          final isDegraded = _isSignatureDegradedForSession(active);
          state = state.copyWith(
            status: SOSStatus.active,
            activeSession: active,
            needsResumeConfirmation: true,
            signatureDegraded: isDegraded,
            isGpsStreaming: false,
            isAudioStreaming: false,
            clearMessage: true,
          );
          _startHeartbeatTimer(active.id);
          _startSessionStatusListener(active.id);
          return true;
        }
        await _resumeSessionStreams(active, entryEpoch: entryEpoch);
        return true;
      }
    } catch (_) {
      // Supabase is not initialized, ignore safely.
    }
    return false;
  }

  /// Konfirmasi eksplisit pengguna untuk melanjutkan sesi SOS lama (> 30 menit) (`SG-02`).
  Future<void> confirmResumeActiveSOS() async {
    final active = state.activeSession;
    if (state.status != SOSStatus.active || active == null) return;
    final entryEpoch = _cancelEpoch;
    final reconcileResult = await _reconcilePendingEndIfAny(active);
    if (!mounted ||
        _cancelEpoch != entryEpoch ||
        _resolveCurrentUserId() != active.userId) {
      return;
    }
    if (reconcileResult == _PendingEndReconcileResult.closed) {
      _stopAllLocalTimersAndStreams();
      state = SOSState();
      return;
    }
    if (reconcileResult == _PendingEndReconcileResult.failed) {
      state = SOSState(
        status: SOSStatus.active,
        activeSession: active,
        needsResumeConfirmation: false,
        signatureDegraded: _isSignatureDegradedForSession(active),
        isGpsStreaming: false,
        isAudioStreaming: false,
        isVideoStreaming: false,
        message:
            'Pembatalan SOS tertunda gagal disinkronkan ke server. Tekan Akhiri Mode Darurat lagi saat koneksi stabil.',
      );
      _startSessionStatusListener(active.id);
      _startPendingEndRetryTimer(active);
      return;
    }
    await _resumeSessionStreams(active, entryEpoch: entryEpoch);
  }

  Future<void> _resumeSessionStreams(SOSSession active, {int? entryEpoch}) async {
    final effectiveEpoch = entryEpoch ?? _cancelEpoch;
    final isDegraded = _isSignatureDegradedForSession(active);
    state = state.copyWith(
      status: SOSStatus.active,
      activeSession: active,
      needsResumeConfirmation: false,
      endedByServer: false,
      clearServerEndedReason: true,
      signatureDegraded: isDegraded,
      isGpsStreaming: active.gpsEnabled,
      isVideoStreaming: active.videoEnabled,
      clearMessage: true,
    );
    _startSessionTimers(active.id);
    _startHeartbeatTimer(active.id);
    _startSessionStatusListener(active.id);
    if (active.gpsEnabled) {
      _startLocationStreaming(active.id);
    }
    // Resume siaran audio-only WebRTC jika session aktif sebelumnya (SG-09)
    if (active.micEnabled && !active.videoEnabled) {
      final success = await _startAudioOnlyBroadcast(
        active.id,
        ownerUserId: active.userId,
        startEpoch: effectiveEpoch,
      );
      if (!mounted ||
          _cancelEpoch != effectiveEpoch ||
          state.status != SOSStatus.active ||
          state.activeSession?.id != active.id ||
          _resolveCurrentUserId() != active.userId) {
        return;
      }
      state = state.copyWith(
        isAudioStreaming: success,
        micPermissionDenied: !success,
      );
    }
    if (mounted &&
        _cancelEpoch == effectiveEpoch &&
        state.status == SOSStatus.active &&
        state.activeSession?.id == active.id) {
      _startAccelerometerWatch();
    }
  }

  /// Aktivasi SOS: mulai session, GPS, dan mic (jika diizinkan guardian).
  /// Jika offline (gagal simpan session), simpan ke Offline Outbox Queue.
  Future<void> activateSOS({
    bool gps = true,
    bool mic = false,
    bool video = false,
  }) async {
    await _initialization;
    if (LocalMessageDatabase.instance.isDecoy) {
      _logger.w('activateSOS diabaikan pada sesi Decoy.');
      return;
    }
    if (_ref != null && !_ref.read(sosFeatureEnabledProvider)) {
      _logger.w('activateSOS diabaikan karena fitur SOS dinonaktifkan oleh pengguna.');
      return;
    }
    if (state.status == SOSStatus.activating ||
        state.status == SOSStatus.active ||
        state.status == SOSStatus.ending ||
        state.status == SOSStatus.queuedOffline) {
      return;
    }

    final ownerUserId = _resolveCurrentUserId() ?? '';
    // K11b: sinkronkan epoch global notifier ke owner-epoch persisten pemilik aktif
    // SEBELUM startEpoch diambil & distempel ke entri/payload offline.
    final startEpoch = await _syncCancelEpochForOwner(ownerUserId);
    if (!mounted ||
        (ownerUserId.isNotEmpty && _resolveCurrentUserId() != ownerUserId)) {
      return;
    }
    final clientRequestId = _generateOpaqueId('sos_req');
    final pressedAtUtc = _nowUtc();

    state = SOSState(status: SOSStatus.activating);
    // P1-12: Tunggu zeroize selesai SEBELUM membuat keypair Ed25519 baru
    // agar zeroize lama tidak menghapus kunci sesi baru. Teardown atomik
    // berpenanda SOS: engine v2 tertutup + zeroize satu antrean, dan
    // bootstrap-dulu berikutnya tahu sebabnya bukan logout/lock (R1).
    try {
      await ProtocolV2Service.instance
          .teardownAtomically(reason: ProtocolV2TeardownReason.sos)
          .timeout(const Duration(seconds: 5));
    } catch (e) {
      // SOS tidak dibatalkan oleh penutupan v2 yang belum
      // terkonfirmasi: engine terkarantina+retry latar, zeroize
      // tetap jalan di dalam teardown sebelum error diteruskan.
      _logger.w(
        'Teardown v2 SOS belum terkonfirmasi, handle '
        'terkarantina+retry latar: $e',
      );
    }

    // Generate ephemeral Ed25519 keypair for SOS telemetry anti-spoofing (SG-08)
    bool signatureDegraded = false;
    try {
      final keyPair = await AegisSafetySignatureService.instance.generateKeyPair();
      _sosKeySlotId = keyPair.keySlotId;
      _sosPublicKeyB64 = keyPair.publicKeyB64;
    } catch (e) {
      signatureDegraded = true;
      _logger.w('Gagal inisialisasi Ed25519 Safety Signature: $e');
    }
    if (_sosPublicKeyB64 == null || _sosPublicKeyB64!.isEmpty) {
      signatureDegraded = true;
    }

    if (startEpoch != _cancelEpoch || _resolveCurrentUserId() != ownerUserId) {
      return;
    }

    // SG-04: Jangan menyalakan mic/mencatat mic_enabled = true jika tidak ada guardian berizin mic
    bool effectiveMic = mic;
    if (effectiveMic && _ref != null) {
      try {
        final allGuardians = _ref.read(guardianProvider);
        final authState = _ref.read(authProvider);
        final guardians = (authState.isGuestActive && !authState.isPinLocked)
            ? _ref.read(sessionVisibilityGateProvider).filterGuardians(
                allGuardians,
              )
            : allGuardians;
        effectiveMic = hasAnyActiveGuardianWithMicPermission(guardians);
      } catch (_) {}
    }

    SOSSession session;
    try {
      session = await _sosRepository.startSOS(
        gps: gps,
        mic: effectiveMic,
        video: video,
        sosPublicKey: _sosPublicKeyB64,
        clientRequestId: clientRequestId,
        pressedAt: pressedAtUtc,
      );
    } catch (e, stack) {
      _logger.e('activateSOS: gagal memulai sesi SOS di server: $e', error: e, stackTrace: stack);
      // Offline / tidak ada sinyal: simpan ke antrean lokal, kirim saat sinyal kembali.
      final queued = await _enqueuePendingSOS(
        gps,
        effectiveMic,
        video,
        pressedAtUtc,
        userId: ownerUserId,
        startEpoch: startEpoch,
        sosPublicKey: _sosPublicKeyB64,
        clientRequestId: clientRequestId,
      );
      if (startEpoch != _cancelEpoch || _resolveCurrentUserId() != ownerUserId) {
        return;
      }
      if (queued) {
        state = SOSState(
          status: SOSStatus.queuedOffline,
          signatureDegraded: signatureDegraded,
          message:
              'SOS belum terkirim. Permintaan tersimpan di perangkat dan akan dikirim saat koneksi tersedia.',
        );
        _schedulePendingFlush();
      } else {
        state = SOSState(
          status: SOSStatus.failed,
          signatureDegraded: signatureDegraded,
          message: 'SOS gagal dimulai. Periksa koneksi, lalu coba lagi.',
        );
      }
      return;
    }

    if (startEpoch != _cancelEpoch || _resolveCurrentUserId() != ownerUserId) {
      await _autoEndCancelledSession(session);
      return;
    }

    // P1-2: Jangan anggap sesi terminal dari server sebagai aktif.
    if (session.status != 'active') {
      state = SOSState(
        status: SOSStatus.idle,
        endedByServer: true,
        serverEndedReason: session.endedReason ?? session.status,
        message: 'Sesi SOS sudah berakhir di server.',
      );
      return;
    }

    await _confirmActiveSession(
      session,
      gps: gps,
      mic: effectiveMic,
      video: video,
      signatureDegraded:
          signatureDegraded || _isSignatureDegradedForSession(session),
      startEpoch: startEpoch,
      ownerUserId: ownerUserId,
    );
  }

  /// Opsi manual korban untuk memulihkan tanda tangan Ed25519 sesudah restart (Keputusan §6).
  Future<void> renewPinnedSessionForSignature() async {
    final session = state.activeSession;
    if (state.status != SOSStatus.active || session == null) return;
    final ownerUid = session.userId;
    final gps = session.gpsEnabled;
    final mic = session.micEnabled;
    final video = session.videoEnabled;
    await endSOS(reason: 'renew_signature');
    if (mounted &&
        _resolveCurrentUserId() == ownerUid &&
        state.status == SOSStatus.idle) {
      await activateSOS(gps: gps, mic: mic, video: video);
    }
  }

  Future<bool> _startAudioOnlyBroadcast(
    String sessionId, {
    required String ownerUserId,
    required int startEpoch,
    bool requireActiveState = true,
  }) async {
    bool isStillValid() {
      if (!mounted ||
          ownerUserId.isEmpty ||
          startEpoch != _cancelEpoch ||
          _resolveCurrentUserId() != ownerUserId) {
        return false;
      }
      if (requireActiveState) {
        return state.status == SOSStatus.active &&
            state.activeSession?.id == sessionId &&
            state.activeSession?.userId == ownerUserId;
      }
      return state.status != SOSStatus.idle && state.status != SOSStatus.ending;
    }

    SosStreamingService? localService;
    try {
      if (!isStillValid()) return false;

      await _stopAudioOnlyBroadcast();
      if (!isStillValid()) return false;

      final factory = audioServiceFactoryForTest;
      final SosStreamingService service;
      if (factory != null) {
        service = factory();
      } else {
        final dynamicTurn =
            TurnCredentialsService.cachedEntry ??
            await TurnCredentialsService.fetchIceServerEntry(
              timeout: const Duration(seconds: 3),
            );
        if (!isStillValid()) return false;
        final rtcConfig = WebRtcConfig.buildIceConfiguration(
          dynamicTurn: dynamicTurn,
        );
        service = SosStreamingService(
          Supabase.instance.client,
          configuration: rtcConfig,
        );
      }
      localService = service;
      final stream = await service.initLocalMedia(audio: true, video: false);
      if (stream == null) {
        await service.cleanUp();
        return false;
      }
      if (!isStillValid()) {
        await service.cleanUp();
        return false;
      }
      final allowedGuardians = await _sosRepository.getMyActiveMediaGuardians();
      if (!isStillValid()) {
        await service.cleanUp();
        return false;
      }
      _audioBroadcastService = service;
      await service.startBroadcast(
        sessionId: sessionId,
        myUserId: ownerUserId,
        allowedGuardianIds: allowedGuardians,
      );
      if (!isStillValid()) {
        // K9a: bersihkan instance `service` lokal itu sendiri — jangan bergantung
        // pada field `_audioBroadcastService` yang mungkin sudah di-null-kan teardown.
        if (identical(_audioBroadcastService, service)) {
          _audioBroadcastService = null;
        }
        await service.stopStream(sessionId, ownerUserId);
        return false;
      }
      return true;
    } catch (e) {
      _logger.w('Gagal memulai siaran audio-only WebRTC SOS: $e');
      if (localService != null) {
        if (identical(_audioBroadcastService, localService)) {
          _audioBroadcastService = null;
        }
        await localService.cleanUp();
      } else {
        await _stopAudioOnlyBroadcast();
      }
      return false;
    }
  }

  Future<void> _stopAudioOnlyBroadcast({
    String? sessionId,
    String? userId,
  }) async {
    final service = _audioBroadcastService;
    _audioBroadcastService = null;
    if (service == null) return;
    if (sessionId != null && userId != null) {
      await service.stopStream(sessionId, userId);
    } else {
      await service.cleanUp();
    }
  }

  Future<void> _stopVideoBroadcastIfRegistered({
    required String sessionId,
    required String userId,
  }) async {
    final stopper = _activeVideoBroadcastStopper;
    if (stopper == null) return;
    try {
      await stopper(sessionId, userId);
    } catch (e) {
      _logger.w('Gagal menghentikan siaran video SOS: $e');
    }
  }

  Future<void> _stopActiveMediaBroadcasts({
    required String sessionId,
    required String userId,
  }) async {
    await _stopAudioOnlyBroadcast(sessionId: sessionId, userId: userId);
    await _stopVideoBroadcastIfRegistered(
      sessionId: sessionId,
      userId: userId,
    );
  }

  @visibleForTesting
  void seedActiveSessionForTest(
    SOSSession session, {
    SosStreamingService? audioBroadcastService,
    bool isAudioStreaming = false,
    bool isVideoStreaming = false,
  }) {
    _audioBroadcastService = audioBroadcastService;
    state = SOSState(
      status: SOSStatus.active,
      activeSession: session,
      isAudioStreaming: isAudioStreaming,
      isVideoStreaming: isVideoStreaming,
    );
  }

  /// Hentikan sementara siaran audio-only saat korban membuka `VideoEmergencyScreen` (`SG-09`).
  Future<void> pauseAudioBroadcastForVideo() async {
    if (_audioBroadcastService != null) {
      _audioBroadcastPausedForVideo = true;
      await _stopAudioOnlyBroadcast();
      if (mounted) {
        state = state.copyWith(isAudioStreaming: false);
      }
    }
  }

  /// Pulihkan siaran audio-only setelah korban keluar dari `VideoEmergencyScreen` (`SG-09`).
  Future<void> resumeAudioBroadcastAfterVideo() async {
    if (!_audioBroadcastPausedForVideo) return;
    _audioBroadcastPausedForVideo = false;
    final startEpoch = _cancelEpoch;
    final session = state.activeSession;
    if (session == null) return;
    await Future<void>.delayed(const Duration(milliseconds: 250));
    final current = state.activeSession;
    if (!mounted ||
        _cancelEpoch != startEpoch ||
        state.status != SOSStatus.active ||
        current == null ||
        current.id != session.id ||
        _resolveCurrentUserId() != session.userId) {
      return;
    }
    if (!current.micEnabled || state.isVideoStreaming) return;
    final success = await _startAudioOnlyBroadcast(
      current.id,
      ownerUserId: session.userId,
      startEpoch: startEpoch,
    );
    if (mounted &&
        _cancelEpoch == startEpoch &&
        state.status == SOSStatus.active &&
        state.activeSession?.id == session.id &&
        _resolveCurrentUserId() == session.userId) {
      state = state.copyWith(
        isAudioStreaming: success,
        micPermissionDenied: !success,
      );
    }
  }

  Future<void> _confirmActiveSession(
    SOSSession session, {
    required bool gps,
    required bool mic,
    required bool video,
    bool signatureDegraded = false,
    int? startEpoch,
    String? ownerUserId,
  }) async {
    final effectiveEpoch = startEpoch ?? _cancelEpoch;
    final effectiveOwner = ownerUserId ?? session.userId;
    if (effectiveEpoch != _cancelEpoch ||
        (effectiveOwner.isNotEmpty &&
            _resolveCurrentUserId() != null &&
            _resolveCurrentUserId() != effectiveOwner)) {
      await _autoEndCancelledSession(session);
      return;
    }

    bool audioStarted = false;
    bool micDenied = false;

    if (mic && !video) {
      audioStarted = await _startAudioOnlyBroadcast(
        session.id,
        ownerUserId: effectiveOwner,
        startEpoch: effectiveEpoch,
        requireActiveState: false,
      );
      micDenied = !audioStarted;
    }

    final isLocationDenied =
        await LocationService.isLocationPermanentlyDenied();

    if (effectiveEpoch != _cancelEpoch ||
        (effectiveOwner.isNotEmpty &&
            _resolveCurrentUserId() != null &&
            _resolveCurrentUserId() != effectiveOwner)) {
      await _autoEndCancelledSession(session);
      return;
    }

    state = SOSState(
      status: SOSStatus.active,
      activeSession: session,
      isGpsStreaming: gps && !isLocationDenied,
      isAudioStreaming: audioStarted,
      isVideoStreaming: video,
      micPermissionDenied: micDenied,
      locationPermissionDenied: isLocationDenied,
      signatureDegraded: signatureDegraded,
      endedByServer: false,
      queueExpiredNotice: false,
    );

    _startSessionTimers(session.id);
    _startHeartbeatTimer(session.id);
    _startSessionStatusListener(session.id);
    try {
      if (gps && !isLocationDenied) {
        _startLocationStreaming(session.id);
      }
      _startAccelerometerWatch();
      resetInactivityTimer();
    } catch (e) {
      _logger.e('Gagal memulai stream sensor lokal saat SOS', error: e);
      // Sesi server tetap aktif meski salah satu stream lokal gagal dimulai.
    }

    try {
      final rawGuardians = await _sosRepository.getMyActiveGuardians();
      final ref = _ref;
      final authState = ref?.read(authProvider);
      final guardians = (ref != null && authState != null)
          ? resolveSosNotificationRecipients(
              rawGuardians: rawGuardians,
              isGuestActive: authState.isGuestActive,
              isPinLocked: authState.isPinLocked,
              gate: ref.read(sessionVisibilityGateProvider),
            )
          : rawGuardians;
      for (final guardian in guardians) {
        // P1-2: Recheck epoch/status/pemilik di tiap iterasi sebelum kirim notifikasi.
        if (!mounted ||
            state.status != SOSStatus.active ||
            state.activeSession?.id != session.id ||
            effectiveEpoch != _cancelEpoch ||
            (effectiveOwner.isNotEmpty &&
                _resolveCurrentUserId() != null &&
                _resolveCurrentUserId() != effectiveOwner)) {
          break;
        }
        if (onSendSosNotificationOverrideForTest != null) {
          await onSendSosNotificationOverrideForTest!(
            guardianId: guardian,
            sessionId: session.id,
            gps: gps,
            mic: mic,
            video: video,
          );
        } else {
          await NotificationService.sendSOSNotification(
            guardianId: guardian,
            sessionId: session.id,
            gps: gps,
            mic: mic,
            video: video,
          );
        }
      }
    } catch (e) {
      _logger.e('Gagal mengirimkan notifikasi SOS ke guardian', error: e);
    }
  }

  /// Akhiri SOS: hentikan semua stream, update session dengan CAS status.
  /// Mengembalikan `true` HANYA jika pembatalan/penutupan benar-benar terkonfirmasi (K7/K8).
  Future<bool> endSOS({String reason = 'manual'}) async {
    if (state.status == SOSStatus.queuedOffline) {
      final ownerUid = _resolveCurrentUserId()?.trim() ?? '';
      if (ownerUid.isEmpty) {
        state = state.copyWith(
          status: SOSStatus.queuedOffline,
          message: 'SOS tertunda gagal dibatalkan: identitas sesi tidak valid.',
        );
        return false;
      }
      state = state.copyWith(status: SOSStatus.ending, clearMessage: true);
      _flushTimer?.cancel();
      _flushTimer = null;
      final prefs = await SharedPreferences.getInstance();
      final owned = await _loadValidOwnedQueueEntries(
        prefs,
        activeUserId: ownerUid,
      );
      final allGenerations = <String>{
        ..._activeQueueGenerations,
        if (_activeQueueGeneration != null &&
            _activeQueueGeneration!.isNotEmpty)
          _activeQueueGeneration!,
        ..._extractGenerations(owned),
      };
      final nextEpoch = await SosTeardownCoordinator.instance
          .bumpOwnerCancelEpochAndRecordTombstones(
            userId: ownerUid,
            generations: allGenerations,
            prefs: prefs,
          );
      _advanceCancelEpoch(nextEpoch);
      final cleared = allGenerations.isEmpty
          ? false
          : await _clearPendingSOS(
              userId: ownerUid,
              generations: allGenerations,
              cancelEpoch: nextEpoch,
            );
      await _pendingFlushOperation;
      if (!mounted || _resolveCurrentUserId() != ownerUid) {
        final activeNow = state.activeSession;
        if (activeNow == null || activeNow.userId == ownerUid) {
          _stopAllLocalTimersAndStreams();
          if (mounted && _resolveCurrentUserId() != ownerUid) {
            state = SOSState();
          }
        }
        return false;
      }
      if (state.status == SOSStatus.active && state.activeSession != null) {
        await _autoEndCancelledSession(state.activeSession!);
        return mounted && state.status == SOSStatus.idle;
      }
      state = cleared
          ? SOSState()
          : SOSState(
              status: SOSStatus.queuedOffline,
              message: 'SOS tertunda gagal dibatalkan. Coba akhiri lagi.',
            );
      return cleared;
    }

    final session = state.activeSession;
    if (state.status != SOSStatus.active || session == null) return false;
    final startEpoch = _cancelEpoch;

    bool isSameActiveEndSession() =>
        mounted &&
        _cancelEpoch == startEpoch &&
        _resolveCurrentUserId() == session.userId;

    void cleanupIfStillOwned() {
      final activeNow = state.activeSession;
      if (activeNow == null || activeNow.userId == session.userId) {
        _stopAllLocalTimersAndStreams();
        if (_sosKeySlotId != null) {
          unawaited(
            AegisMemoryGuardService.instance.zeroizeKey(_sosKeySlotId!),
          );
          _sosKeySlotId = null;
          _sosPublicKeyB64 = null;
        }
        if (mounted && _resolveCurrentUserId() != session.userId) {
          state = SOSState();
        }
      }
    }

    state = state.copyWith(status: SOSStatus.ending, clearMessage: true);

    // Kirim stream_ended (audio & video) saat status sesi di DB masih 'active'
    // agar lolos policy RLS realtime.messages (migrasi 198).
    await _stopActiveMediaBroadcasts(
      sessionId: session.id,
      userId: session.userId,
    );

    try {
      final ended = await _sosRepository.endSession(session.id, reason: reason);
      if (!isSameActiveEndSession()) {
        cleanupIfStillOwned();
        return false;
      }
      // K7 / P0 #4: jika endSession mengembalikan false, cek status aktual server
      // sebelum mengklaim sesi selesai atau membersihkan pending-end.
      if (!ended) {
        Map<String, dynamic>? latest;
        try {
          latest = await _sosRepository.getSessionById(session.id);
        } catch (_) {}
        if (!isSameActiveEndSession()) {
          cleanupIfStillOwned();
          return false;
        }
        if (latest == null || latest['status'] == 'active') {
          await _persistPendingEnd(
            userId: session.userId,
            sessionId: session.id,
            reason: reason,
          );
          if (!isSameActiveEndSession()) {
            cleanupIfStillOwned();
            return false;
          }
          state = state.copyWith(
            status: SOSStatus.active,
            isAudioStreaming: false,
            isVideoStreaming: false,
            message: 'SOS belum terkonfirmasi berakhir di server. Coba lagi.',
          );
          return false;
        }
      }
      await _clearPendingEnd();
    } catch (_) {
      // P1-11: Simpan niat pembatalan offline agar restart tidak me-resume sesi ini.
      await _persistPendingEnd(
        userId: session.userId,
        sessionId: session.id,
        reason: reason,
      );
      if (!isSameActiveEndSession()) {
        cleanupIfStillOwned();
        return false;
      }
      // Jangan tinggalkan media mati diam-diam — tampilkan status jujur.
      state = state.copyWith(
        status: SOSStatus.active,
        isAudioStreaming: false,
        isVideoStreaming: false,
        message: 'SOS gagal diakhiri. Periksa koneksi, lalu coba lagi.',
      );
      return false;
    }

    if (!isSameActiveEndSession()) {
      cleanupIfStillOwned();
      return false;
    }

    _stopAllLocalTimersAndStreams();

    // Sanitasi RAM: zeroize kunci Ed25519 sesi SOS seketika
    if (_sosKeySlotId != null) {
      unawaited(AegisMemoryGuardService.instance.zeroizeKey(_sosKeySlotId!));
      _sosKeySlotId = null;
      _sosPublicKeyB64 = null;
    }

    state = SOSState(); // Reset state
    return true;
  }

  void _handleServerTerminatedSession({
    required String status,
    String? endedReason,
  }) {
    if (!mounted) return;
    final ownerUid = state.activeSession?.userId ?? _resolveCurrentUserId() ?? '';
    _stopAllLocalTimersAndStreams();
    if (_sosKeySlotId != null) {
      unawaited(AegisMemoryGuardService.instance.zeroizeKey(_sosKeySlotId!));
      _sosKeySlotId = null;
      _sosPublicKeyB64 = null;
    }
    final isAutoEnded = status == 'auto_ended';
    final reason = endedReason ?? status;
    final msg = isAutoEnded
        ? 'Sesi SOS berakhir otomatis oleh server (tidak ada aktivitas atau melewati batas durasi). Aktifkan ulang bila masih dalam bahaya.'
        : 'Sesi SOS telah diakhiri di server.';
    if (ownerUid.isNotEmpty) {
      unawaited(
        _persistTerminalNotice(
          userId: ownerUid,
          endedByServer: true,
          queueExpiredNotice: false,
          reason: reason,
          message: msg,
        ),
      );
    }
    state = SOSState(
      status: SOSStatus.idle,
      endedByServer: true,
      serverEndedReason: reason,
      message: msg,
    );
  }

  /// P1-10: Menutup notice global status terminal / antrean kedaluwarsa.
  void dismissSosNotice() {
    if (!mounted || state.status != SOSStatus.idle) return;
    if (!state.endedByServer && !state.queueExpiredNotice) return;
    unawaited(_clearTerminalNotice());
    state = state.copyWith(
      endedByServer: false,
      queueExpiredNotice: false,
      clearServerEndedReason: true,
      clearMessage: true,
    );
  }

  void _startHeartbeatTimer(String sessionId) {
    _heartbeatTimer?.cancel();
    _heartbeatFailures = 0;
    // P1-9: Kirim heartbeat pertama segera tanpa menunggu +5 menit.
    unawaited(sendHeartbeatNow(sessionId));
    _heartbeatTimer = Timer.periodic(sosHeartbeatInterval, (_) {
      unawaited(sendHeartbeatNow(sessionId));
    });
  }

  /// Mengirim satu heartbeat tanpa koordinat untuk memperbarui `last_seen_at` server.
  @visibleForTesting
  Future<void> sendHeartbeatNow(String sessionId) async {
    if (!mounted ||
        state.status != SOSStatus.active ||
        state.activeSession?.id != sessionId) {
      return;
    }
    final startEpoch = _cancelEpoch;
    final ownerUserId = state.activeSession?.userId;
    bool isSameActiveSession() =>
        mounted &&
        state.status == SOSStatus.active &&
        state.activeSession?.id == sessionId &&
        startEpoch == _cancelEpoch &&
        (ownerUserId == null ||
            ownerUserId.isEmpty ||
            _resolveCurrentUserId() == null ||
            _resolveCurrentUserId() == ownerUserId);
    try {
      final res = await _sosRepository.heartbeatSession(sessionId);
      if (!isSameActiveSession()) return;
      _heartbeatFailures = 0;
      final serverStatus = res?['status'] as String?;
      if (serverStatus == 'not_found') {
        _handleServerTerminatedSession(
          status: 'ended',
          endedReason: 'not_found',
        );
      } else if (serverStatus != null && serverStatus != 'active') {
        _handleServerTerminatedSession(
          status: serverStatus,
          endedReason: res?['ended_reason'] as String?,
        );
      }
    } catch (e) {
      if (!isSameActiveSession()) return;
      _heartbeatFailures++;
      _logger.w(
        'Heartbeat SOS gagal (#$_heartbeatFailures, session=$sessionId): $e',
      );
    }
  }

  void _startSessionStatusListener(String sessionId) {
    _ownSessionSubscription?.cancel();
    try {
      _ownSessionSubscription = _sosRepository
          .streamSessionById(sessionId)
          .listen(
            (session) {
              if (!mounted ||
                  state.status != SOSStatus.active ||
                  state.activeSession?.id != sessionId) {
                return;
              }
              if (session != null && session.status != 'active') {
                _handleServerTerminatedSession(
                  status: session.status,
                  endedReason: session.endedReason,
                );
              }
            },
            onError: (Object e) {
              _logger.w('Stream status sesi SOS error: $e');
            },
          );
    } catch (e) {
      _logger.w('Gagal berlangganan stream status sesi SOS: $e');
    }
  }

  void _startSessionTimers(String sessionId) {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (state.status != SOSStatus.active ||
          state.activeSession?.id != sessionId) {
        return;
      }
      state = state.copyWith(elapsedSeconds: state.elapsedSeconds + 1);
    });
  }

  Future<void> _sendLocationPing({
    required String sessionId,
    required String userId,
    required double latitude,
    required double longitude,
    double? accuracy,
  }) async {
    final startEpoch = _cancelEpoch;
    bool isSameActivePingSession() =>
        mounted &&
        state.status == SOSStatus.active &&
        state.activeSession?.id == sessionId &&
        startEpoch == _cancelEpoch &&
        _resolveCurrentUserId() == userId;

    if (!isSameActivePingSession()) return;

    String? signature;
    String? publicKey;
    String? canonicalPayload;
    final slotId = _sosKeySlotId;
    final pubKey = _sosPublicKeyB64;

    if (slotId != null && pubKey != null) {
      try {
        final now = DateTime.now().toUtc();
        canonicalPayload = AegisSafetySignatureService.buildCanonicalPayload(
          senderId: userId,
          timestamp: now,
          latitude: latitude,
          longitude: longitude,
          emergencyType: 'sos',
        );
        signature = await AegisSafetySignatureService.instance.signPayload(
          canonicalPayload: canonicalPayload,
          keySlotId: slotId,
        );
        publicKey = pubKey;
      } catch (e) {
        _logger.w('Gagal menandatangani payload koordinat SOS: $e');
        if (!isSameActivePingSession()) return;
        // P1-12: Jujur tandai sesi sebagai signatureDegraded bila ping dikirim unsigned.
        if (!state.signatureDegraded) {
          state = state.copyWith(signatureDegraded: true);
        }
      }
    }

    if (!isSameActivePingSession()) return;

    await _sosRepository.pingLocation(
      sessionId,
      latitude,
      longitude,
      accuracy: accuracy,
      signature: signature,
      publicKey: publicKey,
      canonicalPayload: canonicalPayload,
    );
  }

  @visibleForTesting
  Future<void> sendLocationPingForTest({
    required String sessionId,
    required String userId,
    required double latitude,
    required double longitude,
    double? accuracy,
    BigInt? keySlotIdOverride,
    String? publicKeyOverride,
  }) async {
    if (keySlotIdOverride != null) _sosKeySlotId = keySlotIdOverride;
    if (publicKeyOverride != null) _sosPublicKeyB64 = publicKeyOverride;
    await _sendLocationPing(
      sessionId: sessionId,
      userId: userId,
      latitude: latitude,
      longitude: longitude,
      accuracy: accuracy,
    );
  }

  static const Duration sosLocationMinInterval = Duration(seconds: 5);
  static const double sosLocationMinDistanceMeters = 10.0;

  DateTime? _lastLocationPingAtUtc;
  double? _lastPingLat;
  double? _lastPingLng;
  bool _isLocationPingInFlight = false;

  @visibleForTesting
  static bool shouldSendSosLocationPing({
    required DateTime? lastSentAtUtc,
    required double? lastLat,
    required double? lastLng,
    required DateTime nowUtc,
    required double lat,
    required double lng,
  }) {
    if (lastSentAtUtc == null || lastLat == null || lastLng == null) {
      return true;
    }
    if (nowUtc.difference(lastSentAtUtc) >= sosLocationMinInterval) {
      return true;
    }
    final movedMeters = TripMonitorService.calculateDistanceMeters(
      lastLat,
      lastLng,
      lat,
      lng,
    );
    return movedMeters >= sosLocationMinDistanceMeters;
  }

  /// Mulai streaming GPS ke Supabase location_pings dengan Ed25519 Safety Signature
  void _startLocationStreaming(String sessionId) {
    _locationSubscription?.cancel();
    _lastLocationPingAtUtc = null;
    _lastPingLat = null;
    _lastPingLng = null;
    _isLocationPingInFlight = false;
    unawaited(LocationService.configureSosTracking());
    // Kirim lokasi pertama segera tanpa membuka Settings OS
    LocationService.getCurrentLocation(allowOpenSettings: false).then((locData) {
      final currentSession = state.activeSession;
      if (state.status == SOSStatus.active &&
          currentSession?.id == sessionId &&
          locData != null) {
        final nowUtc = DateTime.now().toUtc();
        _lastLocationPingAtUtc = nowUtc;
        _lastPingLat = locData.latitude;
        _lastPingLng = locData.longitude;
        _sendLocationPing(
          sessionId: sessionId,
          userId: currentSession!.userId,
          latitude: locData.latitude,
          longitude: locData.longitude,
          accuracy: locData.accuracy,
        ).catchError((e) {
          debugPrint('Location first ping non-fatal error: $e');
        });
      } else if (locData == null) {
        LocationService.isLocationPermanentlyDenied().then((denied) {
          if (denied && mounted) {
            state = state.copyWith(locationPermissionDenied: true);
          }
        });
      }
    }).catchError((e) {
      debugPrint('Location first ping non-fatal error: $e');
    });

    // Listen to location stream (throttled: minimal 5 detik atau perpindahan >= 10m)
    _locationSubscription = LocationService.getLocationStream().listen(
      (locData) {
        final currentSession = state.activeSession;
        if (state.status == SOSStatus.active &&
            currentSession?.id == sessionId &&
            !_isLocationPingInFlight) {
          final lat = locData.latitude;
          final lng = locData.longitude;
          final nowUtc = DateTime.now().toUtc();
          if (!shouldSendSosLocationPing(
            lastSentAtUtc: _lastLocationPingAtUtc,
            lastLat: _lastPingLat,
            lastLng: _lastPingLng,
            nowUtc: nowUtc,
            lat: lat,
            lng: lng,
          )) {
            return;
          }
          _isLocationPingInFlight = true;
          _lastLocationPingAtUtc = nowUtc;
          _lastPingLat = lat;
          _lastPingLng = lng;
          _sendLocationPing(
            sessionId: sessionId,
            userId: currentSession!.userId,
            latitude: lat,
            longitude: lng,
            accuracy: locData.accuracy,
          ).catchError((e) {
            debugPrint('Location stream error: $e');
          }).whenComplete(() {
            _isLocationPingInFlight = false;
          });
        }
      },
      onError: (e) {
        debugPrint('Location stream error: $e');
      },
    );
  }

  /// Pantau akselerometer — deteksi apakah perangkat bergerak atau diam
  void _startAccelerometerWatch() {
    _accelerometerSubscription?.cancel();
    try {
      _accelerometerSubscription = accelerometerEventStream().listen(
        (AccelerometerEvent event) {
          // Magnitude linear akselerasi dalam m/s^2 (akar dari sum of squares)
          final magnitude = math.sqrt(
            event.x * event.x + event.y * event.y + event.z * event.z,
          );
          final delta = (magnitude - _lastAccelMagnitude).abs();
          _deviceIsMoving = delta > _movementThreshold;
          _lastAccelMagnitude = magnitude;
        },
        onError: (_) {},
      );
    } catch (_) {}
  }

  Timer? _inactivityPromptTimer;
  Timer? _inactivityAutoEndTimer;

  /// Toggle video streaming state
  void toggleVideo(bool enabled) {
    if (state.status != SOSStatus.active) return;
    final session = state.activeSession;
    if (!enabled && session != null && _activeVideoBroadcastStopper != null) {
      unawaited(
        _stopVideoBroadcastIfRegistered(
          sessionId: session.id,
          userId: session.userId,
        ),
      );
    }
    state = state.copyWith(
      isVideoStreaming: enabled,
      needsInactivityAck: false,
    );
    resetInactivityTimer();
  }

  // Pengguna menekan layar → batalkan prompt inactivity (blind spot #7).
  void acknowledgeInactivity() {
    if (state.status != SOSStatus.active) return;
    state = state.copyWith(needsInactivityAck: false);
    resetInactivityTimer();
  }

  /// Toggle mic state (mute/unmute atau mulai siaran audio-only bila belum aktif)
  void toggleMic(bool enabled) {
    if (state.status != SOSStatus.active) return;
    final session = state.activeSession;
    if (_audioBroadcastService != null) {
      _audioBroadcastService!.setMicrophoneEnabled(enabled);
      state = state.copyWith(isAudioStreaming: enabled);
    } else if (enabled && session != null && !state.isVideoStreaming) {
      final startEpoch = _cancelEpoch;
      final sessionId = session.id;
      final ownerUid = session.userId;
      unawaited(
        _startAudioOnlyBroadcast(
          sessionId,
          ownerUserId: ownerUid,
          startEpoch: startEpoch,
        ).then((started) {
          if (mounted &&
              _cancelEpoch == startEpoch &&
              state.status == SOSStatus.active &&
              state.activeSession?.id == sessionId &&
              _resolveCurrentUserId() == ownerUid) {
            state = state.copyWith(
              isAudioStreaming: started,
              micPermissionDenied: !started,
            );
          }
        }),
      );
    } else {
      state = state.copyWith(isAudioStreaming: enabled);
    }
    resetInactivityTimer();
  }

  /// Reset inactivity watchdog timer (blind spot #7).
  /// Menit ke-1.5: haptic halus + prompt "Apakah Anda Aman?" (tanpa mematikan
  /// bukti). Menit ke-2: jika perangkat diam & tak ada respon, baru putus video.
  void resetInactivityTimer() {
    if (state.status != SOSStatus.active) return;
    _inactivityPromptTimer?.cancel();
    _inactivityAutoEndTimer?.cancel();
    state = state.copyWith(needsInactivityAck: false);

    _inactivityPromptTimer = Timer(const Duration(seconds: 90), () {
      if (state.status == SOSStatus.active &&
          state.isVideoStreaming &&
          !_deviceIsMoving) {
        HapticService.trigger(MekaarHapticIntent.warning);
        state = state.copyWith(needsInactivityAck: true);
      }
    });

    _inactivityAutoEndTimer = Timer(const Duration(minutes: 2), () {
      // Hanya auto-end jika perangkat benar-benar diam (tidak bergerak)
      if (state.status != SOSStatus.active) return;
      if (state.isVideoStreaming && !_deviceIsMoving) {
        toggleVideo(false);
      } else if (state.isVideoStreaming && _deviceIsMoving) {
        // Perangkat masih bergerak — reset timer lagi
        resetInactivityTimer();
      }
    });
  }

  Future<Map<String, dynamic>?> getOwnSessionWithPing() async {
    return _sosRepository.getOwnActiveSessionWithPing();
  }

  @override
  void dispose() {
    if (_onTeardownResetRef != null) {
      SosTeardownCoordinator.instance
          .unregisterScopedNotifierReset(_onTeardownResetRef!);
    }
    _stopAllLocalTimersAndStreams();
    if (_sosKeySlotId != null) {
      unawaited(AegisMemoryGuardService.instance.zeroizeKey(_sosKeySlotId!));
      _sosKeySlotId = null;
      _sosPublicKeyB64 = null;
    }
    super.dispose();
  }
}

// Global Provider for SOS State
final sosProvider = StateNotifierProvider<SOSNotifier, SOSState>((ref) {
  final repo = ref.watch(sosRepositoryProvider);
  return SOSNotifier(repo, ref);
});
