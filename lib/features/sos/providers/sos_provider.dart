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
import '../../../data/services/location_service.dart';
import '../../../data/services/sos_streaming_service.dart';
import '../../../data/services/supabase_service.dart';
import '../../../data/services/trip_monitor_service.dart';
import '../../../data/services/turn_credentials_service.dart';
import '../../../data/services/notification_service.dart';
import '../../auth/providers/auth_provider.dart';
import '../../guardian/providers/guardian_provider.dart';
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
  final bool signatureDegraded; // true jika pembuatan kunci Ed25519 gagal (SG-08)
  final bool needsResumeConfirmation; // konfirmasi ulang bila sesi SOS lama dilanjutkan (SG-02)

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
    bool clearActiveSession = false,
    bool clearMessage = false,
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
    );
  }
}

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
  StreamSubscription? _locationSubscription;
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
  // kirim otomatis via timer foreground maupun WorkManager Android.
  static const String _pendingKey = 'pending_sos_queue';
  static const MethodChannel _workChannel =
      MethodChannel('com.mekaar.mekaar_chat/call_intent');
  Timer? _flushTimer;
  Future<void>? _pendingFlushOperation;
  late final Future<void> _initialization;
  final Ref? _ref;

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
    _initialization = _initialize();
  }

  Future<void> _initialize() async {
    final restored = await _checkActiveSOS();
    if (restored) return;

    state = SOSState();
    final queued = await _tryFlushPendingSOS();
    if (!queued) state = SOSState();
  }

  Future<void> _scheduleNativeOfflineFlush({
    required bool gps,
    required bool mic,
    required bool video,
    String? sosPublicKey,
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      const supabaseUrl = String.fromEnvironment('SUPABASE_URL');
      const supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');
      final service = SupabaseService();
      final session =
          SupabaseService.isInitialized ? service.client.auth.currentSession : null;
      await _workChannel.invokeMethod('scheduleSosOfflineFlush', {
        'supabaseUrl': supabaseUrl,
        'anonKey': supabaseAnonKey,
        'userId': service.currentUserId ?? '',
        'accessToken': session?.accessToken ?? '',
        'refreshToken': session?.refreshToken ?? '',
        'gps': gps,
        'mic': mic,
        'video': video,
        'sosPublicKey': sosPublicKey ?? '',
      });
    } catch (_) {}
  }

  Future<void> _cancelNativeOfflineFlush() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _workChannel.invokeMethod('cancelSosOfflineFlush');
    } catch (_) {}
  }

  // Simpan payload SOS ke antrean multi-slot lokal (SharedPreferences).
  Future<bool> _enqueuePendingSOS(
    bool gps,
    bool mic,
    bool video,
    DateTime pressedAt, {
    String? sosPublicKey,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final existing = prefs.getStringList(_pendingKey) ?? const <String>[];
      final entryJson = jsonEncode({
        'gps': gps,
        'mic': mic,
        'video': video,
        'pressed_at': pressedAt.toUtc().toIso8601String(),
      });
      final queue = appendPendingSosPayload(existing, entryJson);
      final saved = await prefs.setStringList(_pendingKey, queue);
      if (saved) {
        final parsedEntries = queue
            .map((raw) => jsonDecode(raw) as Map<String, dynamic>)
            .toList(growable: false);
        await _scheduleNativeOfflineFlush(
          gps: parsedEntries.any((e) => e['gps'] == true),
          mic: parsedEntries.any((e) => e['mic'] == true),
          video: parsedEntries.any((e) => e['video'] == true),
          sosPublicKey: sosPublicKey,
        );
      }
      return saved;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _clearPendingSOS() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final removed = await prefs.remove(_pendingKey);
      if (removed) {
        await _cancelNativeOfflineFlush();
      }
      return removed;
    } catch (_) {
      return false;
    }
  }

  // Coba kirim ulang SOS yang tertunda saat sinyal kembali.
  Future<bool> _tryFlushPendingSOS() async {
    if (state.status == SOSStatus.active ||
        state.status == SOSStatus.activating ||
        state.status == SOSStatus.ending) {
      return false;
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      final queue = prefs.getStringList(_pendingKey) ?? [];
      if (queue.isEmpty) return false;
      if (state.status == SOSStatus.active ||
          state.status == SOSStatus.activating ||
          state.status == SOSStatus.ending) {
        return false;
      }

      state = state.copyWith(
        status: SOSStatus.queuedOffline,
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

  Future<void> _flushPendingSOS() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final queue = prefs.getStringList(_pendingKey) ?? [];
      if (queue.isEmpty) {
        _flushTimer?.cancel();
        _flushTimer = null;
        state = SOSState();
        return;
      }

      final parsedEntries = queue
          .map((raw) => jsonDecode(raw) as Map<String, dynamic>)
          .toList(growable: false);
      final gps = parsedEntries.any((e) => e['gps'] == true);
      final mic = parsedEntries.any((e) => e['mic'] == true);
      final video = parsedEntries.any((e) => e['video'] == true);
      final session = await _sosRepository.startSOS(
        gps: gps,
        mic: mic,
        video: video,
      );

      if (state.status != SOSStatus.queuedOffline) {
        try {
          await _sosRepository.endSession(session.id);
        } catch (_) {
          state = SOSState(
            status: SOSStatus.active,
            activeSession: session,
            message: 'SOS sudah aktif. Akhiri Mode Darurat dulu.',
          );
          _startSessionTimers(session.id);
          _startLocationStreaming(session.id);
          _startAccelerometerWatch();
        }
        return;
      }

      final saved = await prefs.remove(_pendingKey);
      if (saved) {
        await _cancelNativeOfflineFlush();
      }
      if (!saved) {
        try {
          await _sosRepository.endSession(session.id);
        } catch (_) {
          await _clearPendingSOS();
          _flushTimer?.cancel();
          _flushTimer = null;
          await _confirmActiveSession(
            session,
            gps: gps,
            mic: mic,
            video: video,
          );
          state = state.copyWith(
            message:
                'Sesi SOS sudah aktif, tetapi antrean lokal gagal diperbarui.',
          );
        }
        return;
      }

      _flushTimer?.cancel();
      _flushTimer = null;
      await _confirmActiveSession(
        session,
        gps: gps,
        mic: mic,
        video: video,
      );
    } catch (e) {
      _logger.w('_flushPendingSOS: gagal memproses antrean SOS tertunda: $e');
      // Tetap queued; timer akan mencoba lagi saat koneksi tersedia.
    }
  }

  Future<bool> _checkActiveSOS() async {
    try {
      final active = await _sosRepository.getActiveSOS();
      if (active != null) {
        _flushTimer?.cancel();
        _flushTimer = null;
        await _clearPendingSOS();
        if (shouldRequireSosResumeConfirmation(startedAt: active.startedAt)) {
          state = state.copyWith(
            status: SOSStatus.active,
            activeSession: active,
            needsResumeConfirmation: true,
            isGpsStreaming: false,
            isAudioStreaming: false,
            clearMessage: true,
          );
          return true;
        }
        await _resumeSessionStreams(active);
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
    await _resumeSessionStreams(active);
  }

  Future<void> _resumeSessionStreams(SOSSession active) async {
    state = state.copyWith(
      status: SOSStatus.active,
      activeSession: active,
      needsResumeConfirmation: false,
      isGpsStreaming: active.gpsEnabled,
      isVideoStreaming: active.videoEnabled,
      clearMessage: true,
    );
    _startSessionTimers(active.id);
    if (active.gpsEnabled) {
      _startLocationStreaming(active.id);
    }
    // Resume siaran audio-only WebRTC jika session aktif sebelumnya (SG-09)
    if (active.micEnabled && !active.videoEnabled) {
      final success = await _startAudioOnlyBroadcast(active.id);
      state = state.copyWith(
        isAudioStreaming: success,
        micPermissionDenied: !success,
      );
    }
    _startAccelerometerWatch();
  }

  /// Aktivasi SOS: mulai session, GPS, dan mic (jika diizinkan guardian).
  /// Jika offline (gagal simpan session), simpan ke Offline Outbox Queue.
  Future<void> activateSOS({
    bool gps = true,
    bool mic = false,
    bool video = false,
  }) async {
    await _initialization;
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

    state = SOSState(status: SOSStatus.activating);
    // Panic SOS Lockdown: Hancurkan seluruh kunci privat dan vault di RAM seketika
    unawaited(AegisMemoryGuardService.instance.zeroizeAllKeys());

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
      );
    } catch (e, stack) {
      _logger.e('activateSOS: gagal memulai sesi SOS di server: $e', error: e, stackTrace: stack);
      // Offline / tidak ada sinyal: simpan ke antrean lokal, kirim saat sinyal kembali.
      final queued = await _enqueuePendingSOS(
        gps,
        effectiveMic,
        video,
        DateTime.now(),
        sosPublicKey: _sosPublicKeyB64,
      );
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

    await _confirmActiveSession(
      session,
      gps: gps,
      mic: effectiveMic,
      video: video,
      signatureDegraded: signatureDegraded,
    );
  }

  Future<bool> _startAudioOnlyBroadcast(String sessionId) async {
    try {
      final userId = SupabaseService().currentUserId;
      if (userId == null) return false;

      await _stopAudioOnlyBroadcast();

      final dynamicTurn =
          TurnCredentialsService.cachedEntry ??
          await TurnCredentialsService.fetchIceServerEntry(
            timeout: const Duration(seconds: 3),
          );
      final rtcConfig = WebRtcConfig.buildIceConfiguration(
        dynamicTurn: dynamicTurn,
      );
      final service = SosStreamingService(
        Supabase.instance.client,
        configuration: rtcConfig,
      );
      final stream = await service.initLocalMedia(audio: true, video: false);
      if (stream == null) {
        await service.cleanUp();
        return false;
      }
      _audioBroadcastService = service;
      final allowedGuardians = await _sosRepository.getMyActiveMediaGuardians();
      await service.startBroadcast(
        sessionId: sessionId,
        myUserId: userId,
        allowedGuardianIds: allowedGuardians,
      );
      return true;
    } catch (e) {
      _logger.w('Gagal memulai siaran audio-only WebRTC SOS: $e');
      await _stopAudioOnlyBroadcast();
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
    await Future<void>.delayed(const Duration(milliseconds: 250));
    final session = state.activeSession;
    if (!mounted || state.status != SOSStatus.active || session == null) return;
    if (!session.micEnabled || state.isVideoStreaming) return;
    final success = await _startAudioOnlyBroadcast(session.id);
    if (mounted) {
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
  }) async {
    bool audioStarted = false;
    bool micDenied = false;

    if (mic && !video) {
      audioStarted = await _startAudioOnlyBroadcast(session.id);
      micDenied = !audioStarted;
    }

    final isLocationDenied =
        await LocationService.isLocationPermanentlyDenied();

    state = SOSState(
      status: SOSStatus.active,
      activeSession: session,
      isGpsStreaming: gps && !isLocationDenied,
      isAudioStreaming: audioStarted,
      isVideoStreaming: video,
      micPermissionDenied: micDenied,
      locationPermissionDenied: isLocationDenied,
      signatureDegraded: signatureDegraded,
    );

    _startSessionTimers(session.id);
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
        await NotificationService.sendSOSNotification(
          guardianId: guardian,
          sessionId: session.id,
          gps: gps,
          mic: mic,
          video: video,
        );
      }
    } catch (e) {
      _logger.e('Gagal mengirimkan notifikasi SOS ke guardian', error: e);
    }
  }

  /// Akhiri SOS: hentikan semua stream, update session
  Future<void> endSOS({String reason = 'manual'}) async {
    if (state.status == SOSStatus.queuedOffline) {
      state = state.copyWith(status: SOSStatus.ending, clearMessage: true);
      _flushTimer?.cancel();
      _flushTimer = null;
      final cleared = await _clearPendingSOS();
      await _pendingFlushOperation;
      if (state.status == SOSStatus.active) return;
      state = cleared
          ? SOSState()
          : SOSState(
              status: SOSStatus.queuedOffline,
              message: 'SOS tertunda gagal dibatalkan. Coba akhiri lagi.',
            );
      return;
    }

    final session = state.activeSession;
    if (state.status != SOSStatus.active || session == null) return;

    state = state.copyWith(status: SOSStatus.ending, clearMessage: true);

    // Kirim stream_ended (audio & video) saat status sesi di DB masih 'active'
    // agar lolos policy RLS realtime.messages (migrasi 198).
    await _stopActiveMediaBroadcasts(
      sessionId: session.id,
      userId: session.userId,
    );

    try {
      await _sosRepository.endSession(session.id, reason: reason);
    } catch (_) {
      state = state.copyWith(
        status: SOSStatus.active,
        isAudioStreaming: false,
        isVideoStreaming: false,
        message: 'SOS gagal diakhiri. Periksa koneksi, lalu coba lagi.',
      );
      return;
    }

    _timer?.cancel();
    _locationSubscription?.cancel();
    _lastLocationPingAtUtc = null;
    _lastPingLat = null;
    _lastPingLng = null;
    _isLocationPingInFlight = false;
    _inactivityTimer?.cancel();
    _accelerometerSubscription?.cancel();
    _audioBroadcastPausedForVideo = false;

    // Sanitasi RAM: zeroize kunci Ed25519 sesi SOS seketika
    if (_sosKeySlotId != null) {
      unawaited(AegisMemoryGuardService.instance.zeroizeKey(_sosKeySlotId!));
      _sosKeySlotId = null;
      _sosPublicKeyB64 = null;
    }

    state = SOSState(); // Reset state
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
    String? signature;
    String? publicKey;
    String? canonicalPayload;

    if (_sosKeySlotId != null && _sosPublicKeyB64 != null) {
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
          keySlotId: _sosKeySlotId!,
        );
        publicKey = _sosPublicKeyB64;
      } catch (e) {
        _logger.w('Gagal menandatangani payload koordinat SOS: $e');
      }
    }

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
    _accelerometerSubscription = accelerometerEventStream().listen((
      AccelerometerEvent event,
    ) {
      // Magnitude linear akselerasi dalam m/s^2 (akar dari sum of squares)
      final magnitude =
          math.sqrt(event.x * event.x + event.y * event.y + event.z * event.z);
      final delta = (magnitude - _lastAccelMagnitude).abs();
      _deviceIsMoving = delta > _movementThreshold;
      _lastAccelMagnitude = magnitude;
    });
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
      unawaited(
        _startAudioOnlyBroadcast(session.id).then((started) {
          if (mounted) {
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
    _timer?.cancel();
    _locationSubscription?.cancel();
    _lastLocationPingAtUtc = null;
    _lastPingLat = null;
    _lastPingLng = null;
    _isLocationPingInFlight = false;
    _inactivityTimer?.cancel();
    _inactivityPromptTimer?.cancel();
    _inactivityAutoEndTimer?.cancel();
    _accelerometerSubscription?.cancel();
    _flushTimer?.cancel();
    unawaited(_stopAudioOnlyBroadcast());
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
