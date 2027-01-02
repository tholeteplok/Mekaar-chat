import 'dart:async';
import 'package:flutter/foundation.dart';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../core/constants/webrtc_config.dart';
import '../../core/utils/call_e2ee_helper.dart';
import '../../features/chat/utils/call_auth_controller.dart';
import '../../features/chat/utils/call_codec_policy.dart';
import '../../features/chat/utils/call_sender_quality_controller.dart';

/// Kode galat terstruktur signaling WebRTC untuk memisahkan error fatal
/// dan non-fatal tanpa pencocokan substring pesan.
enum WebRtcSignalingErrorCode {
  channelSubscribeRetry,
  channelSubscribeFailed,
  channelDisconnected,
  addCandidateFailed,
  sendSignalFailed,
  signalHandlingFailed,
  mediaInitFailed,
  signalingStartFailed,
  offerCreationFailed,
  sdpSigningFailed,
}

/// Galat signaling WebRTC bertipe dengan flag [isFatal] eksplisit.
class WebRtcSignalingError implements Exception {
  final WebRtcSignalingErrorCode code;
  final bool isFatal;
  final String message;
  final Object? cause;

  const WebRtcSignalingError({
    required this.code,
    required this.isFatal,
    required this.message,
    this.cause,
  });

  @override
  String toString() =>
      'WebRtcSignalingError(code: ${code.name}, isFatal: $isFatal, message: $message'
      '${cause != null ? ', cause: $cause' : ''})';
}

/// Menentukan apakah galat signaling bersifat fatal secara terstruktur
/// (tanpa pencocokan substring pesan).
bool isFatalWebRtcSignalingError(Object error) =>
    error is WebRtcSignalingError && error.isFatal;

/// Status video pengirim secara efemeral untuk dikirim melalui sinyal `media_state`.
/// Nilai kawat (`wireValue`) tidak memuat isi media atau metadata server.
enum CallVideoMediaState {
  active('active'),
  pausedWeakSignal('paused_weak_signal'),
  cameraOff('camera_off');

  final String wireValue;
  const CallVideoMediaState(this.wireValue);

  static CallVideoMediaState? fromWireValue(Object? raw) {
    if (raw is! String) return null;
    for (final state in CallVideoMediaState.values) {
      if (state.wireValue == raw) return state;
    }
    return null;
  }
}

class WebRtcSignalingService {
  /// Sumber tunggal topik kanal signaling panggilan.
  static String callChannelTopic(String callId) => 'room_call:$callId';

  /// Menentukan apakah kandidat ICE merupakan kandidat relay (`typ relay`).
  static bool isRelayIceCandidate(String candidateLine) =>
      RegExp(r'\btyp\s+relay\b', caseSensitive: false).hasMatch(candidateLine);

  static const int defaultVideoCaptureWidth = 1280;
  static const int defaultVideoCaptureHeight = 720;
  static const int defaultVideoCaptureFrameRate = 30;

  /// Nilai `--dart-define` untuk uji A/B `degradationPreference` pada sender video.
  /// Default: `balanced` (override: `--dart-define=CALL_VIDEO_DEGRADATION_PREFERENCE=maintain-framerate`).
  static const String defaultVideoDegradationPreferenceDefine =
      String.fromEnvironment(
        'CALL_VIDEO_DEGRADATION_PREFERENCE',
        defaultValue: 'balanced',
      );

  /// Plafon bitrate sender audio (Opus) agar suara terlindungi tanpa mencuri
  /// jalur video pada uplink sempit. Tidak mengubah SDP (FEC/DTX tetap default).
  static const int audioMaxBitrateBps = 32000;

  /// Menetapkan prioritas tinggi dan plafon bitrate pada encoding audio.
  /// Lewat `RTCRtpEncoding` standar, bukan edit SDP.
  static void configureAudioEncoding(RTCRtpEncoding encoding) {
    encoding.priority = RTCPriorityType.high;
    encoding.networkPriority = RTCPriorityType.high;
    encoding.maxBitrate = audioMaxBitrateBps;
  }

  /// Preferensi urutan codec video untuk uji A/B (default `h264_first` untuk
  /// memprioritaskan encoder hardware di Android dengan fallback VP8 otomatis).
  /// Override: `--dart-define=CALL_VIDEO_CODEC_PREFERENCE=auto|vp8_first|h264_first`.
  static const String defaultVideoCodecPreferenceDefine =
      String.fromEnvironment(
        'CALL_VIDEO_CODEC_PREFERENCE',
        defaultValue: 'h264_first',
      );

  /// Memetakan nilai string konfigurasi ke enum [RTCDegradationPreference].
  static RTCDegradationPreference resolveVideoDegradationPreference(
    String raw,
  ) {
    final normalized = raw.trim().toLowerCase();
    switch (normalized) {
      case 'balanced':
        return RTCDegradationPreference.BALANCED;
      case 'maintain-resolution':
      case 'maintain_resolution':
        return RTCDegradationPreference.MAINTAIN_RESOLUTION;
      case 'maintain-framerate':
      case 'maintain_framerate':
      default:
        return RTCDegradationPreference.MAINTAIN_FRAMERATE;
    }
  }

  /// Melindungi lapisan simulcast: jika sender memiliki lebih dari satu encoding
  /// dengan `rid` non-kosong, kembalikan daftar kosong agar parameter tidak disamakan.
  static List<RTCRtpEncoding> selectSingleStreamVideoEncodings(
    List<RTCRtpEncoding> encodings,
  ) {
    if (encodings.length <= 1) return encodings;
    final hasSimulcastRid = encodings.any(
      (e) => e.rid != null && e.rid!.isNotEmpty,
    );
    if (hasSimulcastRid) return const [];
    return <RTCRtpEncoding>[encodings.first];
  }

  /// Menyusun constraint `getUserMedia` panggilan 1:1 (720p 16:9 @ 30 fps).
  /// Menggunakan angka bulat langsung (bukan `{'ideal': int}`) agar diterima
  /// oleh parser Android (`GetUserMediaImpl`) dan iOS (`FlutterRTCMediaStream`).
  static Map<String, dynamic> buildMediaConstraints({
    required bool videoEnabled,
  }) => <String, dynamic>{
    'audio': true,
    'video': videoEnabled
        ? <String, dynamic>{
            'width': defaultVideoCaptureWidth,
            'height': defaultVideoCaptureHeight,
            'frameRate': defaultVideoCaptureFrameRate,
            'facingMode': 'user',
          }
        : false,
  };

  final SupabaseClient _client;
  RealtimeChannel? _channel;
  RTCPeerConnection? _peerConnection;
  MediaStream? localStream;
  MediaStream? remoteStream;

  final Map<String, dynamic> _configuration;
  final RTCDegradationPreference _videoDegradationPreference;

  final List<RTCIceCandidate> _pendingCandidates = <RTCIceCandidate>[];
  final Set<String> _pendingCandidateKeys = <String>{};
  final Set<String> _appliedCandidateKeys = <String>{};
  final List<Map<String, dynamic>> _myLocalCandidates =
      <Map<String, dynamic>>[];
  final Set<String> _localCandidateKeys = <String>{};
  static const int _maxQueuedCandidates = 64;
  static const int _maxCandidateStringLength = 1024;
  static const int _maxSdpMidLength = 64;
  static const int _maxSdpMLineIndex = 31;

  /// Koordinator otentikasi SDP Gelombang 4 (wajib di produksi; null gagal tertutup).
  CallAuthSessionCoordinator? authCoordinator;

  /// Callback saat otentikasi SDP ditolak (fail-closed terminal).
  void Function(String reason)? onAuthRejected;

  /// Callback saat mode otentikasi berubah (mis. migrasi mulus kontak pertama).
  void Function(CallAuthMode mode)? onAuthModeChanged;

  /// Callback saat status verifikasi SDP/SAS terbarui.
  VoidCallback? onAuthStateUpdated;

  /// Callback saat track audio/video lokal berakhir di tengah panggilan (`onEnded`).
  void Function(String kind)? onLocalTrackEnded;

  /// Callback wajib di produksi untuk menyegarkan konfigurasi TURN sebelum ICE restart.
  /// Mengembalikan true bila konfigurasi baru berhasil diterapkan.
  Future<bool> Function(RTCPeerConnection connection)? onRefreshTurnForRestart;
  bool _allowLegacyUnauthenticatedTestHarness = false;
  bool _hasSeenIncomingAuthEnvelope = false;
  bool get hasSeenIncomingAuthEnvelope => _hasSeenIncomingAuthEnvelope;
  int _videoTrackGeneration = 0;
  int _audioTrackGeneration = 0;
  int _candidateFlushGeneration = 0;
  bool _remoteDescriptionSet = false;
  bool _hasCreatedOffer = false;
  bool _hasReceivedAnswer = false;
  bool _tracksAttached = false;
  bool _isCleaningUp = false;
  bool _isCleanedUp = false;

  Map<String, dynamic>? _deferredOffer;
  String? _deferredOfferUserId;
  SdpVerifyResult? _deferredOfferAuthResult;
  bool _calleeJoinedAllowed = true;
  String? _remoteIceUfrag;
  int _localHostCandidates = 0;
  int _localSrflxCandidates = 0;
  int _localRelayCandidates = 0;

  @visibleForTesting
  bool get hasDeferredOffer => _deferredOffer != null;

  /// Cache offer SDP agar bisa dikirim ulang saat penerima mengirim sinyal 'joined'
  /// setelah inisialisasi media selesai (mencegah deadlock signaling).
  Map<String, dynamic>? _cachedOffer;

  /// Cache answer SDP agar bisa dikirim ulang saat menerima duplikat offer
  /// tanpa harus memanggil setRemoteDescription lagi (mencegah InvalidStateError).
  Map<String, dynamic>? _cachedAnswer;

  Timer? _retryTimer;
  int _retryCount = 0;
  static const int _maxRetries = 6;
  final int _channelSubscribeMaxRetries;
  final Duration _channelRetryDelay;

  // ICE Restart state & single-flight guard
  final Duration _iceDisconnectedGrace;
  final Duration _iceRestartAttemptTimeout;
  final Duration _iceRestartRetryDelay;
  final int _maxIceRestartAttempts;
  String? _activeChannelTopic;
  String? _activeUserId;
  String? _expectedPeerUserId;
  bool _strictPeerVerification = false;
  bool _isCaller = false;
  bool _everConnected = false;
  bool _isIceRestartInProgress = false;
  bool _hasPendingIceRestart = false;
  bool _isChannelDisconnected = false;
  bool _hasNotifiedHoldForCurrentRestart = false;
  int _iceRestartAttempts = 0;
  int _totalIceRestartsTriggered = 0;
  DateTime? _lastIceRestartAt;
  RTCIceConnectionState? _lastIceConnectionState;
  String? _lastNetworkSignature;
  String? _lastRemoteOfferSdp;
  String? _lastRemoteAnswerSdp;
  Timer? _iceDisconnectedGraceTimer;
  Timer? _iceRestartTimeoutTimer;
  Timer? _iceRestartRetryTimer;

  String get turnSource => WebRtcConfig.describeTurnSource(_configuration);
  bool get isRelayOnly => _configuration['iceTransportPolicy'] == 'relay';
  int get totalIceRestartsTriggered => _totalIceRestartsTriggered;
  DateTime? get lastIceRestartAt => _lastIceRestartAt;

  /// `true` hanya ketika ICE sedang `disconnected` menunggu timer grace dan belum restart.
  bool get isIceDisconnectedWaitingGrace =>
      !_isCleaningUp &&
      !_isCleanedUp &&
      _everConnected &&
      _lastIceConnectionState ==
          RTCIceConnectionState.RTCIceConnectionStateDisconnected &&
      !_isIceRestartInProgress &&
      (_iceDisconnectedGraceTimer?.isActive ?? false);

  /// Mempercepat ICE restart saat `disconnected` bila media masuk terbukti berhenti.
  /// No-op total jika ICE tidak sedang menunggu grace (mis. `connected` walau bitrate rendah).
  bool accelerateDisconnectedIceRestartIfPending() {
    if (!isIceDisconnectedWaitingGrace) return false;
    _iceDisconnectedGraceTimer?.cancel();
    _iceDisconnectedGraceTimer = null;
    unawaited(_triggerIceRestart(immediate: true));
    return true;
  }

  RTCDegradationPreference get configuredVideoDegradationPreference =>
      _videoDegradationPreference;

  Function(MediaStream stream)? onLocalStream;
  Function(MediaStream stream)? onRemoteStream;
  Function(String state)? onCallStateChange;
  Function(String reason)? onIceRestartFailed;
  Function(String reason)? onIceRestartOrNetworkChanged;
  Function(String? combinedFingerprint)? onDtlsFingerprintReady;
  Function(bool micMuted)? onRemoteMediaStateChanged;
  Function(CallVideoMediaState videoState)? onRemoteVideoStateChanged;
  Function(CallVideoQualityRequest request)? onRemoteVideoQualityRequest;
  Function()? onHangup;
  Function(Object error)? onError;

  @visibleForTesting
  Future<void> Function()? reconnectChannelOverride;

  @visibleForTesting
  Future<void> Function(
    String senderId,
    String type,
    Map<String, dynamic> data,
  )?
  sendSignalOverride;

  @visibleForTesting
  bool get isIceRestartInProgress => _isIceRestartInProgress;

  @visibleForTesting
  int get iceRestartAttempts => _iceRestartAttempts;

  @visibleForTesting
  Future<RTCPeerConnection> Function(Map<String, dynamic> configuration)?
  createPeerConnectionOverride;

  @visibleForTesting
  String? get activeChannelTopic => _activeChannelTopic;

  @visibleForTesting
  void enableLegacyUnauthenticatedHarnessForTest() {
    _allowLegacyUnauthenticatedTestHarness = true;
  }

  @visibleForTesting
  void configureSessionForTest({
    required RTCPeerConnection peerConnection,
    required String myUserId,
    required bool isCaller,
    String? channelTopic,
    String? expectedPeerUserId,
    bool everConnected = true,
    bool allowLegacyUnauthenticatedTestHarness = true,
  }) {
    _peerConnection = peerConnection;
    _activeUserId = myUserId;
    _isCaller = isCaller;
    _activeChannelTopic = channelTopic ?? callChannelTopic('test');
    if (expectedPeerUserId != null && expectedPeerUserId.trim().isNotEmpty) {
      _expectedPeerUserId = expectedPeerUserId.trim();
      _strictPeerVerification = true;
    }
    _everConnected = everConnected;
    _hasCreatedOffer = isCaller && everConnected;
    _hasReceivedAnswer = isCaller && everConnected;
    _remoteDescriptionSet = everConnected;
    _allowLegacyUnauthenticatedTestHarness =
        allowLegacyUnauthenticatedTestHarness;
  }

  @visibleForTesting
  int get pendingCandidateCount => _pendingCandidates.length;

  @visibleForTesting
  void setRemoteIceUfragForTest(String? ufrag) {
    _remoteIceUfrag = ufrag;
  }

  @visibleForTesting
  Future<void> handleSignalForTest(
    Map<String, dynamic> payload,
    String myUserId,
    bool isCaller,
  ) => _handleSignal(payload, myUserId, isCaller);

  @visibleForTesting
  void handleConnectionStateForTest(RTCPeerConnectionState state) =>
      _handleConnectionState(state);

  @visibleForTesting
  void handleIceConnectionStateForTest(RTCIceConnectionState state) =>
      _handleIceConnectionState(state);

  @visibleForTesting
  Future<void> ensureSignalingChannelReadyForTest() =>
      _ensureSignalingChannelReady();

  @visibleForTesting
  void markChannelDisconnectedForTest(bool disconnected) {
    _isChannelDisconnected = disconnected;
  }

  String? _localDtlsFingerprint;
  String? _remoteDtlsFingerprint;
  String? _lastEmittedCombinedFingerprint;
  bool _remoteMicMuted = false;
  CallVideoMediaState _remoteVideoState = CallVideoMediaState.active;

  // Kualitas video adaptif & penjaga serialisasi setParameters
  int _currentVideoQualityLevel = 0;
  bool _isApplyingVideoQuality = false;
  int? _pendingVideoQualityLevel;
  String? _lastLocalOpusFmtp;
  String? _lastRemoteOpusFmtp;
  CallVideoCodecPreference _videoCodecPreference =
      CallVideoCodecPreference.parse(defaultVideoCodecPreferenceDefine);
  CallCodecPreferenceOutcome _lastCodecPreferenceOutcome =
      CallCodecPreferenceOutcome.notRequested;

  /// Hanya untuk pengujian: menimpa preferensi codec video.
  @visibleForTesting
  set videoCodecPreferenceForTest(CallVideoCodecPreference value) =>
      _videoCodecPreference = value;

  /// Ringkasan efemeral preferensi codec untuk diagnostik, mis. `vp8_first:applied`.
  String get codecPreferenceSummary =>
      '${_videoCodecPreference.wireName}:${_lastCodecPreferenceOutcome.wireName}';

  int get currentVideoQualityLevel => _currentVideoQualityLevel;
  String? get lastLocalOpusFmtp => _lastLocalOpusFmtp;
  String? get lastRemoteOpusFmtp => _lastRemoteOpusFmtp;

  /// Menyetel tingkat awal kualitas video sebelum track pertama dipasang.
  void setInitialVideoQualityLevel(int level) {
    _currentVideoQualityLevel = level.clamp(
      0,
      CallSenderQualityController.lowestActiveLevel,
    );
  }

  void _notifyQualityHoldOnce(String reason, {bool force = false}) {
    if ((!force && _hasNotifiedHoldForCurrentRestart) ||
        _isCleaningUp ||
        _isCleanedUp) {
      return;
    }
    _hasNotifiedHoldForCurrentRestart = true;
    onIceRestartOrNetworkChanged?.call(reason);
  }

  /// Status bisu mikrofon lawan bicara secara efemeral (T1, tidak disimpan).
  bool get remoteMicMuted => _remoteMicMuted;

  /// Status video lawan bicara secara efemeral (aktif / dijeda sinyal lemah / kamera mati).
  CallVideoMediaState get remoteVideoState => _remoteVideoState;

  /// Mengirim status mikrofon lokal (dan status video opsional) melalui broadcast `media_state`.
  /// Saat [videoState] bernilai `null`, field `videoState` tidak disertakan agar tetap
  /// kompatibel dengan klien/tes panggilan suara lama.
  Future<void> sendMediaState(
    String myUserId, {
    required bool micMuted,
    CallVideoMediaState? videoState,
  }) async {
    if (_isCleaningUp || _isCleanedUp) return;
    final data = <String, dynamic>{
      'micMuted': micMuted,
      if (videoState != null) 'videoState': videoState.wireValue,
    };
    await _sendSignal(myUserId, 'media_state', data);
  }

  @visibleForTesting
  void setChannelForTest(RealtimeChannel channel) {
    _channel = channel;
  }

  @visibleForTesting
  void handleRemoteMediaStateForTest(bool micMuted) {
    _remoteMicMuted = micMuted;
    if (!_isCleaningUp && !_isCleanedUp) {
      onRemoteMediaStateChanged?.call(micMuted);
    }
  }

  /// Mengirim permintaan plafon kualitas video efemeral ke lawan bicara.
  Future<void> sendVideoQualityRequest(
    String myUserId,
    CallVideoQualityRequest request,
  ) async {
    if (_isCleaningUp || _isCleanedUp) return;
    await _sendSignal(
      myUserId,
      'video_quality_request',
      request.toSignalData(),
    );
  }

  @visibleForTesting
  void handleRemoteVideoStateForTest(CallVideoMediaState videoState) {
    _remoteVideoState = videoState;
    if (!_isCleaningUp && !_isCleanedUp) {
      onRemoteVideoStateChanged?.call(videoState);
    }
  }

  @visibleForTesting
  void handleRemoteVideoQualityRequestForTest(CallVideoQualityRequest request) {
    if (!_isCleaningUp && !_isCleanedUp) {
      onRemoteVideoQualityRequest?.call(request);
    }
  }

  /// Gabungan sidik jari DTLS lokal + remote yang simetris untuk kedua perangkat.
  String? get combinedDtlsFingerprint => CallE2eeHelper.combineDtlsFingerprints(
    _localDtlsFingerprint,
    _remoteDtlsFingerprint,
  );

  void _recordLocalSdpFingerprint(String? sdp) {
    _inspectOpusFmtp(sdp, direction: 'local');
    final fp = CallE2eeHelper.extractDtlsFingerprintFromSdp(sdp);
    if (fp == null) return;
    _localDtlsFingerprint = fp;
    _emitCombinedFingerprintIfChanged();
  }

  void _recordRemoteSdpFingerprint(String? sdp) {
    _inspectOpusFmtp(sdp, direction: 'remote');
    final fp = CallE2eeHelper.extractDtlsFingerprintFromSdp(sdp);
    if (fp == null) return;
    _remoteDtlsFingerprint = fp;
    _emitCombinedFingerprintIfChanged();
  }

  void _inspectOpusFmtp(String? sdp, {required String direction}) {
    if (sdp == null || sdp.isEmpty) return;
    String? opusPt;
    for (final line in sdp.split('\n')) {
      final trimmed = line.trim();
      if (opusPt == null &&
          trimmed.startsWith('a=rtpmap:') &&
          trimmed.toLowerCase().contains('opus/48000')) {
        opusPt = trimmed.substring('a=rtpmap:'.length).split(' ').first;
      } else if (opusPt != null && trimmed.startsWith('a=fmtp:$opusPt ')) {
        if (direction == 'local') {
          _lastLocalOpusFmtp = trimmed;
        } else {
          _lastRemoteOpusFmtp = trimmed;
        }
        debugPrint('🎙️ [WebRTC Opus $direction] $trimmed');
        break;
      }
    }
  }

  void _emitCombinedFingerprintIfChanged() {
    final combined = combinedDtlsFingerprint;
    if (combined == _lastEmittedCombinedFingerprint) return;
    _lastEmittedCombinedFingerprint = combined;
    if (!_isCleaningUp && !_isCleanedUp) {
      onDtlsFingerprintReady?.call(combined);
    }
  }

  @visibleForTesting
  void recordSdpFingerprintsForTest({String? localSdp, String? remoteSdp}) {
    if (localSdp != null) _recordLocalSdpFingerprint(localSdp);
    if (remoteSdp != null) _recordRemoteSdpFingerprint(remoteSdp);
  }

  WebRtcSignalingService(
    this._client, {
    Map<String, dynamic>? configuration,
    RTCDegradationPreference? videoDegradationPreference,
    int initialVideoQualityLevel = 0,
    Duration iceDisconnectedGrace = const Duration(seconds: 3),
    Duration iceRestartAttemptTimeout = const Duration(seconds: 8),
    Duration iceRestartRetryDelay = const Duration(seconds: 2),
    int maxIceRestartAttempts = 3,
    Duration channelRetryDelay = const Duration(seconds: 2),
    int channelSubscribeMaxRetries = 2,
    this.authCoordinator,
    this.onRefreshTurnForRestart,
  }) : _configuration = configuration ?? WebRtcConfig.buildIceConfiguration(),
       _videoDegradationPreference =
           videoDegradationPreference ??
           resolveVideoDegradationPreference(
             defaultVideoDegradationPreferenceDefine,
           ),
       _currentVideoQualityLevel = initialVideoQualityLevel.clamp(
         0,
         CallSenderQualityController.pausedLevel,
       ),
       _iceDisconnectedGrace = iceDisconnectedGrace,
       _iceRestartAttemptTimeout = iceRestartAttemptTimeout,
       _iceRestartRetryDelay = iceRestartRetryDelay,
       _maxIceRestartAttempts = maxIceRestartAttempts,
       _channelRetryDelay = channelRetryDelay,
       _channelSubscribeMaxRetries = channelSubscribeMaxRetries;

  Future<void> initMedia(bool videoEnabled) async {
    final mediaConstraints = buildMediaConstraints(videoEnabled: videoEnabled);

    try {
      final acquiredStream =
          await navigator.mediaDevices.getUserMedia(mediaConstraints);
      if (_isCleaningUp || _isCleanedUp) {
        for (final track in acquiredStream.getTracks()) {
          try {
            await track.stop();
          } catch (_) {}
        }
        try {
          await acquiredStream.dispose();
        } catch (_) {}
        return;
      }
      localStream = acquiredStream;
      _bindLocalTrackLifecycle(acquiredStream);
      if (onLocalStream != null && localStream != null) {
        onLocalStream!(localStream!);
      }
      await _attachLocalTracksIfReady();
      await _processDeferredOfferIfReady();
    } catch (error) {
      _emitError(
        WebRtcSignalingError(
          code: WebRtcSignalingErrorCode.mediaInitFailed,
          isFatal: true,
          message: 'Gagal menyiapkan media panggilan',
          cause: error,
        ),
      );
      rethrow;
    }
  }

  void _bindLocalTrackLifecycle(MediaStream stream) {
    for (final track in stream.getTracks()) {
      _bindSingleTrackEnded(track);
    }
  }

  /// Memeriksa apakah sebuah track media masih hidup (`readyState != 'ended'`).
  /// Aman terhadap mock/fake unit test yang belum mengimplementasikan `readyState`.
  static bool isTrackLive(MediaStreamTrack track) {
    try {
      final dynamic dyn = track;
      final state = dyn.readyState;
      return state != 'ended';
    } catch (_) {
      return true;
    }
  }

  void _bindSingleTrackEnded(MediaStreamTrack track) {
    try {
      track.onEnded = () {
        if (!_isCleaningUp && !_isCleanedUp) {
          final kind = track.kind ?? '';
          unawaited(_detachEndedLocalTrack(track, kind));
          onLocalTrackEnded?.call(kind);
        }
      };
    } catch (_) {
      // Aman untuk track tiruan di unit test yang tidak mengimplementasikan onEnded.
    }
  }

  Future<void> _detachEndedLocalTrack(
    MediaStreamTrack endedTrack,
    String kind,
  ) async {
    final stream = localStream;
    if (stream != null) {
      try {
        await stream.removeTrack(endedTrack);
      } catch (_) {}
    }
    final connection = _peerConnection;
    if (connection != null && kind.isNotEmpty) {
      try {
        final senders = await connection.getSenders();
        for (final sender in senders) {
          final senderTrack = sender.track;
          if (senderTrack != null &&
              (senderTrack.id == endedTrack.id ||
                  (senderTrack.kind == kind && !isTrackLive(senderTrack)))) {
            try {
              await sender.replaceTrack(null);
            } catch (_) {}
          }
        }
      } catch (_) {}
    }
  }

  /// Rollback helper penuh untuk track media baru yang basi atau gagal dipasang (W5a).
  Future<void> _rollbackAcquiredTrack({
    required MediaStream stream,
    required MediaStream acquiredStream,
    MediaStreamTrack? newTrack,
    required bool addedToStream,
    RTCRtpSender? sender,
    required bool usedAddTrack,
    MediaStreamTrack? previousSenderTrack,
  }) async {
    if (sender != null) {
      try {
        await sender.replaceTrack(usedAddTrack ? null : previousSenderTrack);
      } catch (_) {}
    }
    if (newTrack != null) {
      if (addedToStream) {
        try {
          await stream.removeTrack(newTrack);
        } catch (_) {}
      }
      try {
        await newTrack.stop();
      } catch (_) {}
    }
    for (final t in acquiredStream.getTracks()) {
      try {
        await t.stop();
      } catch (_) {}
    }
    try {
      await acquiredStream.dispose();
    } catch (_) {}
  }

  /// Mencoba memperoleh & memasang track kamera baru saat panggilan video yang
  /// awalnya berjalan audio-only atau track kamera sebelumnya sudah `ended`.
  Future<bool> acquireAndAttachVideoTrack() async {
    if (_isCleaningUp || _isCleanedUp) return false;
    final stream = localStream;
    final connection = _peerConnection;
    if (stream == null || connection == null) return false;
    final gen = ++_videoTrackGeneration;
    MediaStream? camStream;
    MediaStreamTrack? newTrack;
    var addedToStream = false;
    RTCRtpSender? attachedSender;
    var usedAddTrack = false;
    MediaStreamTrack? previousSenderTrack;
    try {
      final videoConstraints = buildMediaConstraints(videoEnabled: true)['video'];
      final vConstraints = <String, dynamic>{
        'audio': false,
        'video': videoConstraints,
      };
      camStream = await (getUserMediaOverride != null
          ? getUserMediaOverride!(vConstraints)
          : navigator.mediaDevices.getUserMedia(vConstraints));
      final videoTracks = camStream.getVideoTracks();
      if (videoTracks.isEmpty ||
          _isCleaningUp ||
          _isCleanedUp ||
          gen != _videoTrackGeneration) {
        await _rollbackAcquiredTrack(
          stream: stream,
          acquiredStream: camStream,
          addedToStream: false,
          usedAddTrack: false,
        );
        return false;
      }
      newTrack = videoTracks.first;
      _bindSingleTrackEnded(newTrack);
      await stream.addTrack(newTrack);
      addedToStream = true;
      if (_isCleaningUp || _isCleanedUp || gen != _videoTrackGeneration) {
        await _rollbackAcquiredTrack(
          stream: stream,
          acquiredStream: camStream,
          newTrack: newTrack,
          addedToStream: true,
          usedAddTrack: false,
        );
        return false;
      }
      RTCRtpSender? existingVideoSender;
      try {
        final senders = await connection.getSenders();
        for (final s in senders) {
          if (s.track?.kind == 'video' ||
              (s.track == null && s.senderId.toLowerCase().contains('video'))) {
            existingVideoSender = s;
            break;
          }
        }
      } catch (_) {}
      if (existingVideoSender != null) {
        attachedSender = existingVideoSender;
        previousSenderTrack = existingVideoSender.track;
        await existingVideoSender.replaceTrack(newTrack);
      } else {
        attachedSender = await connection.addTrack(newTrack, stream);
        usedAddTrack = true;
      }
      if (_isCleaningUp || _isCleanedUp || gen != _videoTrackGeneration) {
        await _rollbackAcquiredTrack(
          stream: stream,
          acquiredStream: camStream,
          newTrack: newTrack,
          addedToStream: addedToStream,
          sender: attachedSender,
          usedAddTrack: usedAddTrack,
          previousSenderTrack: previousSenderTrack,
        );
        return false;
      }
      // Bersihkan track video lama yang sudah mati baru sesudah pengganti terpasang.
      for (final oldTrack in List<MediaStreamTrack>.from(stream.getVideoTracks())) {
        if (oldTrack.id != newTrack.id && !isTrackLive(oldTrack)) {
          try {
            await stream.removeTrack(oldTrack);
          } catch (_) {}
        }
      }
      await _applyVideoCodecPreference(connection, attachedSender);
      try {
        await camStream.dispose();
      } catch (_) {}
      onLocalStream?.call(stream);
      return true;
    } catch (e) {
      if (camStream != null) {
        await _rollbackAcquiredTrack(
          stream: stream,
          acquiredStream: camStream,
          newTrack: newTrack,
          addedToStream: addedToStream,
          sender: attachedSender,
          usedAddTrack: usedAddTrack,
          previousSenderTrack: previousSenderTrack,
        );
      }
      debugPrint('⚠️ [WebRTC] Gagal menambah track video pasca-izin: $e');
      return false;
    }
  }

  /// Mencoba memperoleh & memasang ulang track mikrofon baru ketika track audio
  /// sebelumnya berakhir (`readyState == 'ended'`).
  Future<bool> acquireAndAttachAudioTrack() async {
    if (_isCleaningUp || _isCleanedUp) return false;
    final stream = localStream;
    final connection = _peerConnection;
    if (stream == null || connection == null) return false;
    final gen = ++_audioTrackGeneration;
    MediaStream? micStream;
    MediaStreamTrack? newTrack;
    var addedToStream = false;
    RTCRtpSender? attachedSender;
    var usedAddTrack = false;
    MediaStreamTrack? previousSenderTrack;
    try {
      const aConstraints = <String, dynamic>{'audio': true, 'video': false};
      micStream = await (getUserMediaOverride != null
          ? getUserMediaOverride!(aConstraints)
          : navigator.mediaDevices.getUserMedia(aConstraints));
      final audioTracks = micStream.getAudioTracks();
      if (audioTracks.isEmpty ||
          _isCleaningUp ||
          _isCleanedUp ||
          gen != _audioTrackGeneration) {
        await _rollbackAcquiredTrack(
          stream: stream,
          acquiredStream: micStream,
          addedToStream: false,
          usedAddTrack: false,
        );
        return false;
      }
      newTrack = audioTracks.first;
      _bindSingleTrackEnded(newTrack);
      await stream.addTrack(newTrack);
      addedToStream = true;
      if (_isCleaningUp || _isCleanedUp || gen != _audioTrackGeneration) {
        await _rollbackAcquiredTrack(
          stream: stream,
          acquiredStream: micStream,
          newTrack: newTrack,
          addedToStream: true,
          usedAddTrack: false,
        );
        return false;
      }
      RTCRtpSender? existingAudioSender;
      try {
        final senders = await connection.getSenders();
        for (final s in senders) {
          if (s.track?.kind == 'audio' ||
              (s.track == null && s.senderId.toLowerCase().contains('audio'))) {
            existingAudioSender = s;
            break;
          }
        }
      } catch (_) {}
      if (existingAudioSender != null) {
        attachedSender = existingAudioSender;
        previousSenderTrack = existingAudioSender.track;
        await existingAudioSender.replaceTrack(newTrack);
      } else {
        attachedSender = await connection.addTrack(newTrack, stream);
        usedAddTrack = true;
      }
      if (_isCleaningUp || _isCleanedUp || gen != _audioTrackGeneration) {
        await _rollbackAcquiredTrack(
          stream: stream,
          acquiredStream: micStream,
          newTrack: newTrack,
          addedToStream: addedToStream,
          sender: attachedSender,
          usedAddTrack: usedAddTrack,
          previousSenderTrack: previousSenderTrack,
        );
        return false;
      }
      for (final oldTrack in List<MediaStreamTrack>.from(stream.getAudioTracks())) {
        if (oldTrack.id != newTrack.id && !isTrackLive(oldTrack)) {
          try {
            await stream.removeTrack(oldTrack);
          } catch (_) {}
        }
      }
      try {
        await micStream.dispose();
      } catch (_) {}
      onLocalStream?.call(stream);
      return true;
    } catch (e) {
      if (micStream != null) {
        await _rollbackAcquiredTrack(
          stream: stream,
          acquiredStream: micStream,
          newTrack: newTrack,
          addedToStream: addedToStream,
          sender: attachedSender,
          usedAddTrack: usedAddTrack,
          previousSenderTrack: previousSenderTrack,
        );
      }
      debugPrint('⚠️ [WebRTC] Gagal menambah track audio pasca-ended: $e');
      return false;
    }
  }

  Future<void> _attachLocalTracksIfReady() async {
    final connection = _peerConnection;
    final stream = localStream;
    if (connection == null ||
        stream == null ||
        _tracksAttached ||
        _isCleaningUp ||
        _isCleanedUp) {
      return;
    }
    _tracksAttached = true;
    final videoSpec =
        CallSenderQualityController.ladder[_currentVideoQualityLevel.clamp(
          0,
          CallSenderQualityController.pausedLevel,
        )];
    for (final track in stream.getTracks()) {
      final sender = await connection.addTrack(track, stream);
      if (track.kind == 'video') {
        await _applyVideoCodecPreference(connection, sender);
      }
      try {
        final params = sender.parameters;
        final encodings = params.encodings;
        if (encodings != null && encodings.isNotEmpty) {
          final isAudio = track.kind == 'audio';
          final targetPriority = isAudio
              ? RTCPriorityType.high
              : RTCPriorityType.low;
          final targetEncodings = isAudio
              ? encodings
              : selectSingleStreamVideoEncodings(encodings);
          if (targetEncodings.isEmpty) continue;
          if (!isAudio) {
            params.degradationPreference = _videoDegradationPreference;
          }
          for (final enc in targetEncodings) {
            if (isAudio) {
              configureAudioEncoding(enc);
              continue;
            }
            enc.priority = targetPriority;
            enc.networkPriority = targetPriority;
            if (!isAudio) {
              enc.active = videoSpec.videoActive;
              enc.maxBitrate = videoSpec.maxBitrate;
              enc.maxFramerate = videoSpec.maxFramerate;
              enc.scaleResolutionDownBy = videoSpec.scaleResolutionDownBy;
            }
          }
          await sender.setParameters(params);
        }
      } catch (e) {
        debugPrint(
          '⚠️ [WebRTC] Gagal memasang prioritas sender ${track.kind}: $e',
        );
      }
    }
  }

  /// Menerapkan preferensi urutan codec video pada transceiver sender.
  /// Tidak pernah menggagalkan panggilan: kegagalan hanya dicatat sebagai outcome.
  Future<void> _applyVideoCodecPreference(
    RTCPeerConnection connection,
    RTCRtpSender sender,
  ) async {
    _lastCodecPreferenceOutcome = await CallVideoCodecPolicy.apply(
      preference: _videoCodecPreference,
      getCapabilities: () async =>
          (await getRtpSenderCapabilities('video')).codecs,
      setCodecPreferences: (codecs) async {
        final transceivers = await connection.getTransceivers();
        for (final t in transceivers) {
          if (t.sender.senderId == sender.senderId) {
            await t.setCodecPreferences(codecs);
            return;
          }
        }
        throw StateError('transceiver sender tidak ditemukan');
      },
    );
    if (_lastCodecPreferenceOutcome !=
        CallCodecPreferenceOutcome.notRequested) {
      debugPrint('🎞️ [WebRTC Codec] preferensi=$codecPreferenceSummary');
    }
  }

  /// Menyesuaikan parameter encoding video pengirim berdasarkan tingkat tangga (0..7)
  /// secara serial (tanpa `setParameters` tumpang tindih). Audio tidak pernah disentuh
  /// dan lapisan simulcast (dengan `rid`) tidak pernah disamakan.
  Future<void> applyVideoQualityLevel(int level) async {
    final clamped = level.clamp(0, CallSenderQualityController.pausedLevel);
    _currentVideoQualityLevel = clamped;
    if (_isCleaningUp || _isCleanedUp) return;

    if (_isApplyingVideoQuality) {
      _pendingVideoQualityLevel = clamped;
      return;
    }

    _isApplyingVideoQuality = true;
    try {
      int targetLevel = clamped;
      while (true) {
        _pendingVideoQualityLevel = null;
        final connection = _peerConnection;
        if (connection == null || _isCleaningUp || _isCleanedUp) break;

        final spec = CallSenderQualityController.ladder[targetLevel];
        final senders = await connection.getSenders();
        if (_isCleaningUp || _isCleanedUp) break;
        for (final sender in senders) {
          if (sender.track?.kind != 'video') continue;
          final params = sender.parameters;
          final encodings = params.encodings;
          if (encodings == null || encodings.isEmpty) continue;
          final targetEncodings = selectSingleStreamVideoEncodings(encodings);
          if (targetEncodings.isEmpty) continue;
          params.degradationPreference = _videoDegradationPreference;
          for (final enc in targetEncodings) {
            enc.active = spec.videoActive;
            enc.maxBitrate = spec.maxBitrate;
            enc.maxFramerate = spec.maxFramerate;
            enc.scaleResolutionDownBy = spec.scaleResolutionDownBy;
            enc.priority = RTCPriorityType.low;
            enc.networkPriority = RTCPriorityType.low;
          }
          await sender.setParameters(params);
        }

        final nextPending = _pendingVideoQualityLevel;
        if (nextPending == null || nextPending == targetLevel) break;
        targetLevel = nextPending;
      }
    } catch (e) {
      debugPrint(
        '⚠️ [WebRTC] Gagal menerapkan tingkat kualitas video $clamped: $e',
      );
    } finally {
      _isApplyingVideoQuality = false;
    }
  }

  Future<void> _processDeferredOfferIfReady() async {
    final offer = _deferredOffer;
    final uid = _deferredOfferUserId;
    final authResult = _deferredOfferAuthResult;
    final connection = _peerConnection;
    if (offer == null ||
        uid == null ||
        connection == null ||
        localStream == null ||
        _isCleaningUp ||
        _isCleanedUp) {
      return;
    }
    _deferredOffer = null;
    _deferredOfferUserId = null;
    _deferredOfferAuthResult = null;
    if (authCoordinator?.mode == CallAuthMode.blocked) {
      _pendingCandidates.clear();
      _pendingCandidateKeys.clear();
      return;
    }
    // W3a: Cek ulang deferred offer terhadap registri envelope saat diterapkan.
    final envelopeSeenNow = _hasSeenIncomingAuthEnvelope ||
        CallAuthEnvelopeRegistry.hasSeen(authCoordinator?.callId);
    final isPlainOffer = offer['auth'] == null;
    if (isPlainOffer &&
        (envelopeSeenNow ||
            authResult?.outcome == SdpVerifyOutcome.downgradeToLegacyAllowed &&
                envelopeSeenNow)) {
      _pendingCandidates.clear();
      _pendingCandidateKeys.clear();
      _emitError(
        WebRtcSignalingError(
          code: WebRtcSignalingErrorCode.signalHandlingFailed,
          isFatal: true,
          message:
              'Deferred offer polos ditolak: envelope terotentikasi sudah terlihat.',
        ),
      );
      onAuthRejected?.call(
        'Deferred offer polos ditolak: envelope terotentikasi sudah terlihat.',
      );
      return;
    }
    debugPrint(
      '📩 [WEBRTC_SIGNAL] Media siap, memproses deferred offer tertunda.',
    );
    try {
      await _processOfferData(connection, uid, offer, authResult: authResult);
    } catch (error) {
      _emitError(
        WebRtcSignalingError(
          code: WebRtcSignalingErrorCode.signalHandlingFailed,
          isFatal: false,
          message: 'Gagal memproses offer tertunda',
          cause: error,
        ),
      );
    }
  }

  Future<MediaStream>? _unifiedRemoteStreamFuture;

  @visibleForTesting
  Future<MediaStream> Function(Map<String, dynamic> constraints)?
      getUserMediaOverride;

  @visibleForTesting
  void setDeferredOfferForTest({
    required String userId,
    required Map<String, dynamic> offer,
    SdpVerifyResult? authResult,
  }) {
    _deferredOfferUserId = userId;
    _deferredOffer = offer;
    _deferredOfferAuthResult = authResult;
  }

  @visibleForTesting
  Future<void> processDeferredOfferForTest() => _processDeferredOfferIfReady();

  @visibleForTesting
  Future<Map<String, dynamic>?> buildSignedSdpPayloadForTest({
    required String? sdp,
    required String type,
    required String role,
  }) =>
      _buildSignedSdpPayload(sdp: sdp, type: type, role: role);

  @visibleForTesting
  void bumpVideoTrackGenerationForTest() => _videoTrackGeneration++;

  @visibleForTesting
  set hasSeenIncomingAuthEnvelopeForTest(bool value) =>
      _hasSeenIncomingAuthEnvelope = value;

  @visibleForTesting
  Future<MediaStream> Function(String label)? createRemoteStreamOverride;

  @visibleForTesting
  set peerConnectionForTest(RTCPeerConnection? pc) => _peerConnection = pc;

  /// Mengambil statistik WebRTC terkini dari peer connection aktif.
  /// Satu-satunya titik pemanggilan `getStats()` di seluruh `lib/`.
  Future<List<StatsReport>?> getPeerStats() async {
    final connection = _peerConnection;
    if (connection == null) return null;
    try {
      return await connection.getStats();
    } catch (_) {
      return null;
    }
  }

  /// Membaca `degradationPreference` aktual dari sender video aktif secara read-only
  /// untuk keperluan diagnostik Tahap 0 (tanpa mengubah parameter sender).
  Future<String?> getActiveVideoDegradationPreference() async {
    final connection = _peerConnection;
    if (connection == null || _isCleaningUp || _isCleanedUp) return null;
    try {
      final senders = await connection.getSenders();
      for (final sender in senders) {
        if (sender.track?.kind != 'video') continue;
        final pref = sender.parameters.degradationPreference;
        if (pref != null) {
          return pref.name;
        }
      }
    } catch (_) {}
    return null;
  }

  @visibleForTesting
  int get localCandidateCount => _myLocalCandidates.length;

  @visibleForTesting
  void addLocalCandidateForTest(Map<String, dynamic> candidateData) {
    _myLocalCandidates.add(candidateData);
  }

  @visibleForTesting
  void handleTrackEvent(RTCTrackEvent event) {
    if (event.streams.isNotEmpty) {
      remoteStream = event.streams[0];
      if (onRemoteStream != null) {
        onRemoteStream!(remoteStream!);
      }
      return;
    }

    // Unified Plan fallback: beberapa platform mengirim onTrack tanpa streams[].
    // Kumpulkan track ke satu stream terpadu agar audio/video tetap dirender.
    unawaited(_attachUnifiedTrackWithoutStream(event.track));
  }

  Future<void> _attachUnifiedTrackWithoutStream(MediaStreamTrack track) async {
    try {
      final streamFactory =
          createRemoteStreamOverride ?? createLocalMediaStream;
      final streamFuture = _unifiedRemoteStreamFuture ??= streamFactory(
        'remote_unified',
      );
      final stream = await streamFuture;
      if (_isCleaningUp || _isCleanedUp) return;

      final alreadyAdded = stream.getTracks().any((t) => t.id == track.id);
      if (!alreadyAdded) {
        await stream.addTrack(track);
      }
      if (_isCleaningUp || _isCleanedUp) return;

      remoteStream = stream;
      onRemoteStream?.call(stream);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('[WebRTC] Gagal menyusun remote stream tanpa msid: $e');
      }
    }
  }

  RealtimeChannel _createPrivateChannel(String topic) => _client.channel(
    topic,
    opts: const RealtimeChannelConfig(private: true),
  );

  Future<void> startSignaling({
    required String roomId,
    required String callId,
    required String myUserId,
    required String expectedPeerUserId,
    required bool isCaller,
    required bool isVideo,
    bool deferJoinedUntilMediaReady = false,
  }) async {
    _calleeJoinedAllowed = !deferJoinedUntilMediaReady;
    try {
      final normalizedCallId = callId.trim();
      final normalizedPeerId = expectedPeerUserId.trim();
      if (normalizedCallId.isEmpty || normalizedPeerId.isEmpty) {
        final err = WebRtcSignalingError(
          code: WebRtcSignalingErrorCode.signalingStartFailed,
          isFatal: true,
          message: 'Identitas lawan panggilan tidak valid',
        );
        _emitError(err);
        throw err;
      }
      if (!_allowLegacyUnauthenticatedTestHarness && authCoordinator == null) {
        final err = WebRtcSignalingError(
          code: WebRtcSignalingErrorCode.sdpSigningFailed,
          isFatal: true,
          message: 'Koordinator otentikasi panggilan wajib tersedia.',
        );
        _emitError(err);
        throw err;
      }
      debugPrint(
        '📡 [WebRTC ICE] Mulai signaling callId=$normalizedCallId '
        '(turnSource=${WebRtcConfig.describeTurnSource(_configuration)}, '
        'hasStaticTurn=${WebRtcConfig.hasTurnServer}, '
        'hasDynamicTurn=${WebRtcConfig.hasDynamicTurn}, '
        'relayPolicy=${_configuration['iceTransportPolicy'] ?? 'all'})',
      );
      _activeUserId = myUserId;
      _expectedPeerUserId = normalizedPeerId;
      _strictPeerVerification = true;
      _isCaller = isCaller;
      final channelTopic = callChannelTopic(normalizedCallId);
      _activeChannelTopic = channelTopic;
      final pcFactory = createPeerConnectionOverride ?? createPeerConnection;
      _peerConnection = await pcFactory(_configuration);
      await _attachLocalTracksIfReady();

      _peerConnection!.onIceCandidate = (RTCIceCandidate candidate) {
        if (candidate.candidate != null) {
          final candStr = candidate.candidate ?? '';
          final candMid = candidate.sdpMid;
          final candIdx = candidate.sdpMLineIndex;
          if (!_isValidAndBoundedCandidate(
            candidate: candStr,
            sdpMid: candMid,
            sdpMLineIndex: candIdx,
          )) {
            return;
          }
          if (isRelayOnly && !isRelayIceCandidate(candStr)) {
            debugPrint(
              '🛡️ [WebRTC ICE] Anti-IP Leak: kandidat non-relay dibuang.',
            );
            return;
          }
          String candType = 'unknown';
          if (candStr.contains('typ host')) {
            candType = 'host (lokal)';
            _localHostCandidates++;
          } else if (candStr.contains('typ srflx')) {
            candType = 'srflx (STUN NAT)';
            _localSrflxCandidates++;
          } else if (candStr.contains('typ relay')) {
            candType = 'relay (TURN server)';
            _localRelayCandidates++;
          }
          debugPrint('📡 [WebRTC ICE] Kandidat ditemukan: $candType');

          final dedupKey = _candidateDedupKey(candStr, candMid, candIdx);
          if (_myLocalCandidates.length >= _maxQueuedCandidates ||
              !_localCandidateKeys.add(dedupKey)) {
            return;
          }
          final candData = {
            'candidate': candStr,
            'sdpMid': candMid,
            'sdpMLineIndex': candIdx,
          };
          _myLocalCandidates.add(candData);
          _sendSignal(myUserId, 'candidate', candData);
        }
      };

      _peerConnection!.onTrack = handleTrackEvent;

      _peerConnection!.onConnectionState = (RTCPeerConnectionState state) {
        _handleConnectionState(state);
      };

      _peerConnection!.onIceConnectionState = (RTCIceConnectionState state) {
        _handleIceConnectionState(state);
      };

      // Topik dispesifikkan ke ID panggilan unik melalui sumber tunggal callChannelTopic
      _channel = _createPrivateChannel(channelTopic);

      _channel!.onBroadcast(
        event: 'signal',
        callback: (payload) async {
          await _handleSignal(payload, myUserId, isCaller);
        },
      );

      // Subscribe ke channel dengan retry untuk menangani WebSocket transient timeout
      await _subscribeChannelWithRetry(channelTopic, myUserId, isCaller);

      if (_isCleaningUp || _isCleanedUp || _channel == null) {
        return;
      }

      if (isCaller) {
        if (onCallStateChange != null) {
          onCallStateChange!('calling');
        }
        await _sendSignal(myUserId, 'caller_ready', {});
      } else {
        if (onCallStateChange != null) {
          // Penerima yang sudah mengangkat langsung berstatus 'connecting' (bukan 'ringing')
          onCallStateChange!('connecting');
        }
        // Penerima memancarkan sinyal 'joined' secara berkala (handshake retry)
        // hanya jika izin mikrofon & keputusan mode sudah lolos.
        if (_calleeJoinedAllowed) {
          _startHandshakeRetry(myUserId, 'joined', {});
        }
      }
    } catch (error) {
      if (error is! WebRtcSignalingError) {
        _emitError(
          WebRtcSignalingError(
            code: WebRtcSignalingErrorCode.signalingStartFailed,
            isFatal: true,
            message: 'Gagal memulai signaling panggilan',
            cause: error,
          ),
        );
      }
      rethrow;
    }
  }

  /// Dipanggil setelah izin mikrofon dan keputusan mode lolos pada penerima.
  void announceCalleeJoined(String myUserId) {
    _calleeJoinedAllowed = true;
    if (!_isCaller &&
        !_isCleaningUp &&
        !_isCleanedUp &&
        !_remoteDescriptionSet) {
      _startHandshakeRetry(myUserId, 'joined', {});
    }
  }

  static String? _extractIceUfrag(String? sdp) {
    if (sdp == null || sdp.isEmpty) return null;
    final m = RegExp(r'^a=ice-ufrag:(\S+)', multiLine: true).firstMatch(sdp);
    return m?.group(1);
  }

  static String? _extractCandidateUfrag(String candidate) {
    final m = RegExp(r'\bufrag\s+(\S+)').firstMatch(candidate);
    return m?.group(1);
  }

  void _startHandshakeRetry(
    String myUserId,
    String type,
    Map<String, dynamic> data,
  ) {
    _retryTimer?.cancel();
    _retryCount = 0;

    _sendSignal(myUserId, type, data);

    _retryTimer = Timer.periodic(const Duration(milliseconds: 1500), (_) {
      if (_isCleaningUp || _isCleanedUp) {
        _retryTimer?.cancel();
        return;
      }

      if (type == 'joined' && (_hasCreatedOffer || _remoteDescriptionSet)) {
        _retryTimer?.cancel();
        return;
      }

      if (type == 'offer' && _hasReceivedAnswer) {
        _retryTimer?.cancel();
        return;
      }

      _retryCount++;
      if (_retryCount >= _maxRetries) {
        _retryTimer?.cancel();
        return;
      }

      _sendSignal(myUserId, type, data);
    });
  }

  /// Subscribe ke Supabase Realtime channel dengan retry otomatis.
  /// Menangani kasus WebSocket reconnect / transient timeout.
  Future<void> _subscribeChannelWithRetry(
    String channelTopic,
    String myUserId,
    bool isCaller, {
    bool isReconnect = false,
  }) async {
    Object? lastError;

    for (int attempt = 0; attempt <= _channelSubscribeMaxRetries; attempt++) {
      if (_isCleaningUp || _isCleanedUp || _channel == null) {
        return;
      }

      // Jika bukan percobaan pertama, tunggu sebelum retry
      if (attempt > 0) {
        // Bersihkan channel lama dan buat ulang dengan topik yang sama
        final oldChannel = _channel;
        _channel = null;
        if (oldChannel != null) {
          try {
            await oldChannel.unsubscribe();
          } catch (_) {}
          try {
            await _client.removeChannel(oldChannel);
          } catch (_) {}
        }

        await Future<void>.delayed(_channelRetryDelay);

        if (_isCleaningUp || _isCleanedUp) return;

        // Re-create channel dengan topic yang sama
        _channel = _createPrivateChannel(channelTopic);

        // Re-register broadcast handler pada channel baru
        _channel!.onBroadcast(
          event: 'signal',
          callback: (payload) async {
            await _handleSignal(payload, myUserId, isCaller);
          },
        );
      }

      final currentChannel = _channel;
      if (currentChannel == null || _isCleaningUp || _isCleanedUp) {
        return;
      }

      final subscribed = Completer<void>();
      currentChannel.subscribe((status, [error]) {
        if (!identical(_channel, currentChannel) ||
            _isCleaningUp ||
            _isCleanedUp) {
          return;
        }
        if (status == RealtimeSubscribeStatus.subscribed) {
          if (!subscribed.isCompleted) {
            subscribed.complete();
          }
        } else if (status == RealtimeSubscribeStatus.channelError ||
            status == RealtimeSubscribeStatus.timedOut ||
            status == RealtimeSubscribeStatus.closed) {
          final failure =
              error ??
              StateError('Gagal berlangganan kanal panggilan: ${status.name}');
          if (!subscribed.isCompleted) {
            subscribed.completeError(failure);
          } else {
            _isChannelDisconnected = true;
            _emitError(
              WebRtcSignalingError(
                code: WebRtcSignalingErrorCode.channelDisconnected,
                isFatal: false,
                message: 'Kanal panggilan terputus sementara (${status.name})',
                cause: error,
              ),
            );
          }
        }
      });

      try {
        await subscribed.future;
        if (_isCleaningUp || _isCleanedUp) return;
        _isChannelDisconnected = false;
        return; // Berhasil subscribe
      } catch (e) {
        if (_isCleaningUp || _isCleanedUp) return;
        lastError = e;
        if (attempt < _channelSubscribeMaxRetries) {
          _emitError(
            WebRtcSignalingError(
              code: WebRtcSignalingErrorCode.channelSubscribeRetry,
              isFatal: false,
              message:
                  'Percobaan ulang berlangganan kanal (${attempt + 1}/${_channelSubscribeMaxRetries + 1})',
              cause: e,
            ),
          );
        }
      }
    }

    if (_isCleaningUp || _isCleanedUp) return;

    // Semua percobaan gagal
    final err = WebRtcSignalingError(
      code: WebRtcSignalingErrorCode.channelSubscribeFailed,
      isFatal: !isReconnect,
      message:
          'Gagal berlangganan kanal panggilan setelah ${_channelSubscribeMaxRetries + 1} percobaan',
      cause: lastError,
    );
    _emitError(err);
    throw err;
  }

  /// Pemicu manual pembentukan Offer (dipanggil jika DB status = 'answered' tetapi broadcast 'joined' terlewati)
  Future<void> createOfferIfPending(String myUserId) async {
    final connection = _peerConnection;
    if (connection == null ||
        _hasCreatedOffer ||
        _isCleaningUp ||
        _isCleanedUp) {
      return;
    }

    try {
      _hasCreatedOffer = true;
      // Bersihkan kandidat basi SEBELUM setLocalDescription agar kandidat ICE
      // awal (termasuk `typ relay` dari TURN) tidak terhapus sebelum ditransmisikan.
      _myLocalCandidates.clear();
      _localCandidateKeys.clear();

      final offer = await connection.createOffer();
      final offerData = await _buildSignedSdpPayload(
        sdp: offer.sdp,
        type: offer.type ?? 'offer',
        role: 'offer',
      );
      if (offerData == null) {
        _hasCreatedOffer = false;
        return;
      }

      await connection.setLocalDescription(offer);
      _recordLocalSdpFingerprint(offer.sdp);

      _cachedOffer = offerData;

      _startHandshakeRetry(myUserId, 'offer', offerData);
      authCoordinator?.markLocalSdpSent();
      onAuthStateUpdated?.call();
      _retransmitLocalCandidates(myUserId);
    } catch (error) {
      _hasCreatedOffer = false;
      _emitError(
        WebRtcSignalingError(
          code: WebRtcSignalingErrorCode.offerCreationFailed,
          isFatal: false,
          message: 'Gagal membuat offer SDP',
          cause: error,
        ),
      );
    }
  }

  Future<Map<String, dynamic>?> _buildSignedSdpPayload({
    required String? sdp,
    required String type,
    required String role,
  }) async {
    final coordinator = authCoordinator;
    if (coordinator == null) {
      if (_allowLegacyUnauthenticatedTestHarness) {
        return {'sdp': sdp, 'type': type};
      }
      _emitError(
        WebRtcSignalingError(
          code: WebRtcSignalingErrorCode.sdpSigningFailed,
          isFatal: true,
          message: 'Koordinator otentikasi panggilan tidak tersedia.',
        ),
      );
      return null;
    }
    if (coordinator.mode == CallAuthMode.legacyUnauthenticated) {
      // W3b: Tolak SDP polos keluar bila peer terbukti sudah mengirim envelope.
      if (_hasSeenIncomingAuthEnvelope ||
          CallAuthEnvelopeRegistry.hasSeen(coordinator.callId)) {
        _emitError(
          WebRtcSignalingError(
            code: WebRtcSignalingErrorCode.sdpSigningFailed,
            isFatal: true,
            message:
                'SDP legacy polos ditolak: panggilan sudah terikat envelope terotentikasi.',
          ),
        );
        onAuthRejected?.call(
          'SDP legacy polos ditolak: panggilan sudah terikat envelope terotentikasi.',
        );
        return null;
      }
      coordinator.recordLegacyLocalSdp(sdp);
      return {'sdp': sdp, 'type': type};
    }
    if (coordinator.mode == CallAuthMode.blocked) {
      _emitError(
        WebRtcSignalingError(
          code: WebRtcSignalingErrorCode.sdpSigningFailed,
          isFatal: true,
          message: 'Panggilan diblokir oleh kebijakan keamanan.',
        ),
      );
      return null;
    }
    if (sdp == null || sdp.trim().isEmpty) {
      _emitError(
        WebRtcSignalingError(
          code: WebRtcSignalingErrorCode.sdpSigningFailed,
          isFatal: true,
          message: 'SDP kosong pada mode panggilan terotentikasi.',
        ),
      );
      onAuthRejected?.call('SDP kosong pada mode panggilan terotentikasi.');
      return null;
    }
    final signedPayload = await coordinator.signOutgoingSdp(
      sdp: sdp,
      role: role,
    );
    if (signedPayload == null) {
      _emitError(
        WebRtcSignalingError(
          code: WebRtcSignalingErrorCode.sdpSigningFailed,
          isFatal: true,
          message: 'Gagal menandatangani SDP panggilan.',
        ),
      );
      return null;
    }
    onAuthStateUpdated?.call();
    return signedPayload;
  }

  bool _isValidAndBoundedCandidate({
    required Object? candidate,
    required Object? sdpMid,
    required Object? sdpMLineIndex,
  }) {
    if (candidate is! String ||
        candidate.isEmpty ||
        candidate.length > _maxCandidateStringLength) {
      return false;
    }
    if (sdpMid != null &&
        (sdpMid is! String || sdpMid.length > _maxSdpMidLength)) {
      return false;
    }
    if (sdpMLineIndex != null &&
        (sdpMLineIndex is! int ||
            sdpMLineIndex < 0 ||
            sdpMLineIndex > _maxSdpMLineIndex)) {
      return false;
    }
    return true;
  }

  String _candidateDedupKey(
    String candidate,
    String? sdpMid,
    int? sdpMLineIndex,
  ) =>
      '$candidate|${sdpMid ?? ''}|${sdpMLineIndex ?? ''}';

  void _retransmitLocalCandidates(String myUserId) {
    for (final candData in _myLocalCandidates) {
      _sendSignal(myUserId, 'candidate', candData);
    }
  }

  /// Mengekstrak tipe sinyal WebRTC dengan aman.
  /// Supabase SDK (realtime_client) menimpa `payload['type']` menjadi `'broadcast'`,
  /// sehingga pengirim menyertakan `signal_type`. Sebagai lapisan pertahanan ganda
  /// (resiliensi jika pengirim masih versi lama), fungsi ini juga memeriksa isi `data`.
  static String? extractSignalType(Map<String, dynamic> payload) {
    // 1. Prioritas utama: signal_type eksplisit yang dikirim oleh klien
    final explicitType = payload['signal_type'] as String?;
    if (explicitType != null && explicitType.isNotEmpty) {
      return explicitType;
    }

    // 2. Fallback: payload['type'] jika bukan 'broadcast'
    final rawType = payload['type'] as String?;
    if (rawType != null && rawType != 'broadcast') {
      return rawType;
    }

    // 3. Smart payload sniffing (resiliensi jika pengirim masih versi lama atau sinyal ter-overwrite SDK)
    final data = payload['data'] as Map<String, dynamic>?;
    if (data != null) {
      final dataType = data['type'] as String?;
      if (dataType == 'offer' || dataType == 'answer') {
        return dataType;
      }
      if (data.containsKey('candidate')) {
        return 'candidate';
      }
      if (data.containsKey('callId')) {
        return 'device_ringing';
      }
    }

    return null;
  }

  Future<void> _handleSignal(
    Map<String, dynamic> payload,
    String myUserId,
    bool isCaller,
  ) async {
    try {
      final sender = payload['sender'] as String?;
      if (sender == null || sender.trim().isEmpty || sender == myUserId) {
        return;
      }
      if (_strictPeerVerification ||
          (_expectedPeerUserId != null && _expectedPeerUserId!.isNotEmpty)) {
        if (sender != _expectedPeerUserId) {
          debugPrint(
            '🛡️ [WEBRTC_SIGNAL] Menolak sinyal dari pengirim tidak dikenal: $sender',
          );
          return;
        }
      }

      final type = extractSignalType(payload);
      final data = payload['data'] as Map<String, dynamic>?;
      debugPrint(
        '📩 [WEBRTC_SIGNAL] Menerima sinyal type=$type dari sender=$sender',
      );

      final connection = _peerConnection;
      if (type == null || connection == null) {
        return;
      }

      switch (type) {
        case 'device_ringing':
          if (isCaller) {
            debugPrint(
              '🔔 [WEBRTC_SIGNAL] Perangkat lawan aktif berdering, memperbarui status pemanggil',
            );
            if (onCallStateChange != null) {
              onCallStateChange!('ringing');
            }
          }
          break;

        case 'caller_ready':
          if (!isCaller && _calleeJoinedAllowed) {
            _startHandshakeRetry(myUserId, 'joined', {});
          }
          break;

        case 'joined':
          if (isCaller && !_hasCreatedOffer) {
            await createOfferIfPending(myUserId);
          } else if (isCaller && _hasCreatedOffer) {
            // PERBAIKAN DEADLOCK: Kirim ulang Offer yang sudah dibuat bila belum menerima Answer
            // Mengatasi kasus penerima baru siap setelah inisialisasi media beberapa detik kemudian
            if (_cachedOffer != null && !_hasReceivedAnswer) {
              await _sendSignal(myUserId, 'offer', _cachedOffer!);
            }
            _retransmitLocalCandidates(myUserId);
          }
          break;

        case 'offer':
          if (!isCaller && data != null) {
            if (data['auth'] != null) {
              _hasSeenIncomingAuthEnvelope = true;
              CallAuthEnvelopeRegistry.markSeen(authCoordinator?.callId);
            }
            final coordinator = authCoordinator;
            if (coordinator == null && !_allowLegacyUnauthenticatedTestHarness) {
              onAuthRejected?.call('Koordinator otentikasi panggilan tidak tersedia.');
              break;
            }
            SdpVerifyResult? authCheck;
            if (coordinator != null) {
              authCheck = await coordinator.verifyIncomingSdp(
                signalSenderId: sender,
                data: data,
                expectedRole: 'offer',
              );
              if (authCheck.outcome == SdpVerifyOutcome.rejected) {
                debugPrint(
                  '🛡️ [WEBRTC_SIGNAL] Offer ditolak oleh verifikasi keamanan: ${authCheck.error}',
                );
                onAuthRejected?.call('Panggilan tidak dapat diverifikasi.');
                break;
              }
              if (authCheck.outcome ==
                  SdpVerifyOutcome.downgradeToLegacyAllowed) {
                onAuthModeChanged?.call(coordinator.mode);
              }
              if (authCheck.outcome == SdpVerifyOutcome.verifiedDuplicate) {
                if (_cachedAnswer != null) {
                  await _sendSignal(myUserId, 'answer', _cachedAnswer!);
                  _retransmitLocalCandidates(myUserId);
                }
                break;
              }
            }
            _retryTimer?.cancel();
            if (localStream == null) {
              _deferredOffer = data;
              _deferredOfferUserId = myUserId;
              _deferredOfferAuthResult = authCheck;
              debugPrint(
                '⏳ [WEBRTC_SIGNAL] Offer diterima sebelum media siap; ditahan sampai initMedia selesai.',
              );
              break;
            }
            await _processOfferData(
              connection,
              myUserId,
              data,
              authResult: authCheck,
            );
          }
          break;

        case 'answer':
          if (isCaller && data != null) {
            if (data['auth'] != null) {
              _hasSeenIncomingAuthEnvelope = true;
              CallAuthEnvelopeRegistry.markSeen(authCoordinator?.callId);
            }
            final answerSdp = data['sdp'] as String?;
            final coordinator = authCoordinator;
            if (coordinator == null && !_allowLegacyUnauthenticatedTestHarness) {
              onAuthRejected?.call('Koordinator otentikasi panggilan tidak tersedia.');
              break;
            }
            SdpVerifyResult? authCheck;
            if (coordinator != null) {
              authCheck = await coordinator.verifyIncomingSdp(
                signalSenderId: sender,
                data: data,
                expectedRole: 'answer',
              );
              if (authCheck.outcome == SdpVerifyOutcome.rejected) {
                debugPrint(
                  '🛡️ [WEBRTC_SIGNAL] Answer ditolak oleh verifikasi keamanan: ${authCheck.error}',
                );
                onAuthRejected?.call('Panggilan tidak dapat diverifikasi.');
                break;
              }
              if (authCheck.outcome ==
                  SdpVerifyOutcome.downgradeToLegacyAllowed) {
                onAuthModeChanged?.call(coordinator.mode);
              }
              if (authCheck.outcome == SdpVerifyOutcome.verifiedDuplicate) {
                break;
              }
            } else if (_hasReceivedAnswer &&
                answerSdp != null &&
                answerSdp == _lastRemoteAnswerSdp) {
              break;
            }
            _retryTimer?.cancel();
            await connection.setRemoteDescription(
              RTCSessionDescription(data['sdp'], data['type']),
            );
            _hasReceivedAnswer = true;
            _lastRemoteAnswerSdp = answerSdp;
            _remoteIceUfrag = _extractIceUfrag(answerSdp);
            _appliedCandidateKeys.clear();
            _recordRemoteSdpFingerprint(answerSdp);
            _remoteDescriptionSet = true;
            if (coordinator != null && authCheck != null && answerSdp != null) {
              try {
                await coordinator.markRemoteSdpApplied(
                  sdp: answerSdp,
                  verifyResult: authCheck,
                );
              } catch (_) {
                onAuthRejected?.call('Panggilan tidak dapat diverifikasi.');
                break;
              }
              if (authCheck.outcome ==
                  SdpVerifyOutcome.downgradeToLegacyAllowed) {
                onAuthModeChanged?.call(coordinator.mode);
              }
              onAuthStateUpdated?.call();
            }
            await _flushPendingCandidates();
          }
          break;

        case 'ice_restart_request':
          if (isCaller && _everConnected) {
            unawaited(_triggerIceRestart(immediate: true));
          }
          break;

        case 'candidate':
          if (data != null) {
            final rawCand = data['candidate'];
            final rawMid = data['sdpMid'];
            final rawIdx = data['sdpMLineIndex'];
            if (!_isValidAndBoundedCandidate(
              candidate: rawCand,
              sdpMid: rawMid,
              sdpMLineIndex: rawIdx,
            )) {
              break;
            }
            final candStr = rawCand as String;
            final midStr = rawMid as String?;
            final idxInt = rawIdx as int?;
            final candUfrag = _extractCandidateUfrag(candStr);
            final dedupKey = _candidateDedupKey(candStr, midStr, idxInt);
            final candidate = RTCIceCandidate(candStr, midStr, idxInt);
            final ufragMismatch = _remoteDescriptionSet &&
                _remoteIceUfrag != null &&
                candUfrag != null &&
                candUfrag != _remoteIceUfrag;
            if (ufragMismatch) {
              // Kandidat ufrag generasi baru yang tiba mendahului offer restart
              // selalu ditahan di antrean agar tidak hilang saat offer diterapkan,
              // baik sesudah maupun sebelum pernah tersambung.
              if (_pendingCandidates.length < _maxQueuedCandidates &&
                  _pendingCandidateKeys.add(dedupKey)) {
                _pendingCandidates.add(candidate);
              }
              break;
            }
            if (_remoteDescriptionSet) {
              if (_appliedCandidateKeys.contains(dedupKey)) {
                break;
              }
              try {
                await connection.addCandidate(candidate);
                _appliedCandidateKeys.add(dedupKey);
                if (_appliedCandidateKeys.length > _maxQueuedCandidates) {
                  _appliedCandidateKeys.remove(_appliedCandidateKeys.first);
                }
              } catch (error) {
                _emitError(
                  WebRtcSignalingError(
                    code: WebRtcSignalingErrorCode.addCandidateFailed,
                    isFatal: false,
                    message: 'Gagal menambahkan kandidat ICE',
                    cause: error,
                  ),
                );
              }
            } else {
              if (_pendingCandidates.length >= _maxQueuedCandidates ||
                  !_pendingCandidateKeys.add(dedupKey)) {
                break;
              }
              _pendingCandidates.add(candidate);
            }
          }
          break;

        case 'hangup':
          await cleanUp();
          if (onHangup != null) {
            onHangup!();
          }
          break;

        case 'media_state':
          if (data != null) {
            if (data.containsKey('micMuted')) {
              final muted = data['micMuted'] == true;
              _remoteMicMuted = muted;
              if (!_isCleaningUp && !_isCleanedUp) {
                onRemoteMediaStateChanged?.call(muted);
              }
            }
            if (data.containsKey('videoState')) {
              final parsedVideoState = CallVideoMediaState.fromWireValue(
                data['videoState'],
              );
              if (parsedVideoState != null) {
                _remoteVideoState = parsedVideoState;
                if (!_isCleaningUp && !_isCleanedUp) {
                  onRemoteVideoStateChanged?.call(parsedVideoState);
                }
              }
            }
          }
          break;

        case 'video_quality_request':
          if (data != null) {
            final parsedRequest = CallVideoQualityRequest.fromSignalData(data);
            if (parsedRequest != null && !_isCleaningUp && !_isCleanedUp) {
              onRemoteVideoQualityRequest?.call(parsedRequest);
            }
          }
          break;
      }
    } catch (error) {
      _emitError(
        WebRtcSignalingError(
          code: WebRtcSignalingErrorCode.signalHandlingFailed,
          isFatal: false,
          message: 'Gagal memproses sinyal WebRTC',
          cause: error,
        ),
      );
    }
  }

  Future<void> _processOfferData(
    RTCPeerConnection connection,
    String myUserId,
    Map<String, dynamic> data, {
    SdpVerifyResult? authResult,
  }) async {
    final incomingSdp = data['sdp'] as String?;
    // Guard duplikat offer: hanya lewati bila SDP identik dengan offer terakhir
    // (offer baru untuk ICE restart harus diproses ulang dan dijawab answer baru).
    if (_cachedAnswer != null &&
        _remoteDescriptionSet &&
        incomingSdp != null &&
        incomingSdp == _lastRemoteOfferSdp) {
      await _sendSignal(myUserId, 'answer', _cachedAnswer!);
      _retransmitLocalCandidates(myUserId);
      return;
    }

    final incomingUfrag = _extractIceUfrag(incomingSdp);
    final isRemoteRestartOffer = _everConnected ||
        _remoteDescriptionSet ||
        (incomingUfrag != null &&
            _remoteIceUfrag != null &&
            incomingUfrag != _remoteIceUfrag);
    if (isRemoteRestartOffer) {
      _totalIceRestartsTriggered++;
      _lastIceRestartAt = DateTime.now();
      _notifyQualityHoldOnce('remote_ice_restart', force: true);
      final refreshFn = onRefreshTurnForRestart;
      if (refreshFn == null && !_allowLegacyUnauthenticatedTestHarness) {
        _failIceRestart('Konfigurasi penyegaran relay tidak tersedia');
        return;
      }
      if (refreshFn != null) {
        final refreshed = await refreshFn(connection);
        if (!refreshed && isRelayOnly) {
          _failIceRestart('Relay tidak tersedia');
          return;
        }
      }
    }
    await connection.setRemoteDescription(
      RTCSessionDescription(data['sdp'], data['type']),
    );
    _myLocalCandidates.clear();
    _localCandidateKeys.clear();
    _appliedCandidateKeys.clear();
    _lastRemoteOfferSdp = incomingSdp;
    _remoteIceUfrag = _extractIceUfrag(incomingSdp);
    _recordRemoteSdpFingerprint(incomingSdp);
    _remoteDescriptionSet = true;
    final coordinator = authCoordinator;
    if (coordinator != null && authResult != null && incomingSdp != null) {
      try {
        await coordinator.markRemoteSdpApplied(
          sdp: incomingSdp,
          verifyResult: authResult,
        );
      } catch (_) {
        onAuthRejected?.call('Panggilan tidak dapat diverifikasi.');
        return;
      }
      if (authResult.outcome == SdpVerifyOutcome.downgradeToLegacyAllowed) {
        onAuthModeChanged?.call(coordinator.mode);
      }
      onAuthStateUpdated?.call();
    }
    await _flushPendingCandidates();

    final answer = await connection.createAnswer();
    final answerData = await _buildSignedSdpPayload(
      sdp: answer.sdp,
      type: answer.type ?? 'answer',
      role: 'answer',
    );
    if (answerData == null) {
      return;
    }
    await connection.setLocalDescription(answer);
    _recordLocalSdpFingerprint(answer.sdp);

    _cachedAnswer = answerData;

    await _sendSignal(myUserId, 'answer', answerData);
    authCoordinator?.markLocalSdpSent();
    onAuthStateUpdated?.call();
    _retransmitLocalCandidates(myUserId);
  }

  Future<void> _flushPendingCandidates() async {
    final connection = _peerConnection;
    if (connection == null || _pendingCandidates.isEmpty) {
      return;
    }
    final flushGen = ++_candidateFlushGeneration;
    final deferredForNextUfrag = <RTCIceCandidate>[];
    // Proses per-item agar kandidat baru yang tiba selama `await addCandidate`
    // tidak pernah terhapus saat buffer dikosongkan.
    while (_pendingCandidates.isNotEmpty &&
        _remoteDescriptionSet &&
        !_isCleaningUp &&
        !_isCleanedUp &&
        flushGen == _candidateFlushGeneration) {
      final candidate = _pendingCandidates.removeAt(0);
      final candStr = candidate.candidate ?? '';
      final key = _candidateDedupKey(
        candStr,
        candidate.sdpMid,
        candidate.sdpMLineIndex,
      );
      _pendingCandidateKeys.remove(key);
      final candUfrag = _extractCandidateUfrag(candStr);
      if (_remoteIceUfrag != null &&
          candUfrag != null &&
          candUfrag != _remoteIceUfrag) {
        deferredForNextUfrag.add(candidate);
        continue;
      }
      if (_appliedCandidateKeys.contains(key)) {
        continue;
      }
      try {
        await connection.addCandidate(candidate);
        _appliedCandidateKeys.add(key);
        if (_appliedCandidateKeys.length > _maxQueuedCandidates) {
          _appliedCandidateKeys.remove(_appliedCandidateKeys.first);
        }
      } catch (error) {
        _emitError(
          WebRtcSignalingError(
            code: WebRtcSignalingErrorCode.addCandidateFailed,
            isFatal: false,
            message: 'Gagal menerapkan kandidat ICE tertunda',
            cause: error,
          ),
        );
      }
    }
    // Kembalikan kandidat generasi berbeda ke antrean agar tidak hilang.
    for (final deferred in deferredForNextUfrag) {
      final candStr = deferred.candidate ?? '';
      final key = _candidateDedupKey(
        candStr,
        deferred.sdpMid,
        deferred.sdpMLineIndex,
      );
      if (_pendingCandidates.length < _maxQueuedCandidates &&
          _pendingCandidateKeys.add(key)) {
        _pendingCandidates.add(deferred);
      }
    }
  }

  bool get _isIceRestartPendingOrActive =>
      _isIceRestartInProgress ||
      (_iceDisconnectedGraceTimer?.isActive ?? false) ||
      (_iceRestartRetryTimer?.isActive ?? false);

  void _handleConnectionState(RTCPeerConnectionState state) {
    debugPrint('📡 [WebRTC ConnectionState] state=${state.name}');
    if (onCallStateChange == null) {
      return;
    }
    switch (state) {
      case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
        if (_isIceRestartInProgress) {
          onCallStateChange!('reconnecting');
          break;
        }
        _retryTimer?.cancel();
        onCallStateChange!('connected');
        break;
      case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
        onCallStateChange!(
          (_isIceRestartPendingOrActive || _everConnected)
              ? 'reconnecting'
              : 'disconnected',
        );
        break;
      case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
        if (_isIceRestartPendingOrActive) {
          onCallStateChange!('reconnecting');
        } else if (_everConnected &&
            _iceRestartAttempts < _maxIceRestartAttempts) {
          onCallStateChange!('reconnecting');
          unawaited(_triggerIceRestart(immediate: true));
        } else {
          onCallStateChange!('failed');
        }
        break;
      case RTCPeerConnectionState.RTCPeerConnectionStateClosed:
        _cancelIceRestartTimers();
        onCallStateChange!('closed');
        break;
      case RTCPeerConnectionState.RTCPeerConnectionStateNew:
      case RTCPeerConnectionState.RTCPeerConnectionStateConnecting:
        break;
    }
  }

  void _handleIceConnectionState(RTCIceConnectionState state) {
    _lastIceConnectionState = state;
    debugPrint(
      '📡 [WebRTC IceConnectionState] state=${state.name} '
      '(turnSource=${WebRtcConfig.describeTurnSource(_configuration)}, '
      'kandidat host=$_localHostCandidates, srflx=$_localSrflxCandidates, '
      'relay=$_localRelayCandidates, hasStaticTurn=${WebRtcConfig.hasTurnServer}, '
      'hasDynamicTurn=${WebRtcConfig.hasDynamicTurn})',
    );
    switch (state) {
      case RTCIceConnectionState.RTCIceConnectionStateConnected:
      case RTCIceConnectionState.RTCIceConnectionStateCompleted:
        _everConnected = true;
        _retryTimer?.cancel();
        _cancelIceRestartTimers();
        _isIceRestartInProgress = false;
        _hasPendingIceRestart = false;
        _hasNotifiedHoldForCurrentRestart = false;
        _iceRestartAttempts = 0;
        unawaited(applyVideoQualityLevel(_currentVideoQualityLevel));
        onCallStateChange?.call('connected');
        break;
      case RTCIceConnectionState.RTCIceConnectionStateFailed:
        if (_isIceRestartPendingOrActive) {
          onCallStateChange?.call('reconnecting');
          break;
        }
        if (_everConnected && _iceRestartAttempts < _maxIceRestartAttempts) {
          onCallStateChange?.call('reconnecting');
          unawaited(_triggerIceRestart(immediate: true));
        } else {
          onCallStateChange?.call('failed');
          if (_everConnected) {
            onIceRestartFailed?.call('Koneksi terputus');
          }
        }
        break;
      case RTCIceConnectionState.RTCIceConnectionStateDisconnected:
        onCallStateChange?.call('reconnecting');
        if (_everConnected) {
          _scheduleDisconnectedIceRestart();
        }
        break;
      case RTCIceConnectionState.RTCIceConnectionStateClosed:
        _cancelIceRestartTimers();
        onCallStateChange?.call('closed');
        break;
      default:
        break;
    }
  }

  /// Dipanggil saat jaringan perangkat berubah (mis. Wi-Fi <-> seluler) selama panggilan aktif.
  void notifyNetworkChanged(String networkSignature) {
    if (_isCleaningUp || _isCleanedUp) return;
    if (_lastNetworkSignature == null) {
      _lastNetworkSignature = networkSignature;
      return;
    }
    if (networkSignature == _lastNetworkSignature) return;
    _lastNetworkSignature = networkSignature;

    if (!_everConnected) return;
    _notifyQualityHoldOnce('network_change:$networkSignature');
    _isChannelDisconnected = true;
    onCallStateChange?.call('reconnecting');
    if (networkSignature == 'none') {
      _scheduleDisconnectedIceRestart();
    } else {
      unawaited(_triggerIceRestart(immediate: true));
    }
  }

  void _scheduleDisconnectedIceRestart() {
    if (_isIceRestartInProgress ||
        _iceDisconnectedGraceTimer?.isActive == true) {
      return;
    }
    _iceDisconnectedGraceTimer = Timer(_iceDisconnectedGrace, () {
      if (_isCleaningUp || _isCleanedUp) return;
      unawaited(_triggerIceRestart(immediate: true));
    });
  }

  Future<void> _ensureSignalingChannelReady() async {
    if (!_isChannelDisconnected && _channel != null) return;
    if (reconnectChannelOverride != null) {
      await reconnectChannelOverride!();
      _isChannelDisconnected = false;
      return;
    }
    final topic = _activeChannelTopic;
    final uid = _activeUserId;
    if (topic == null || uid == null || _isCleaningUp || _isCleanedUp) return;
    if (_isChannelDisconnected && _channel != null) {
      final oldChannel = _channel;
      _channel = null;
      if (oldChannel != null) {
        try {
          await oldChannel.unsubscribe();
        } catch (_) {}
        try {
          await _client.removeChannel(oldChannel);
        } catch (_) {}
      }
    }
    if (_isCleaningUp || _isCleanedUp) return;
    if (_channel == null) {
      _channel = _createPrivateChannel(topic);
      _channel!.onBroadcast(
        event: 'signal',
        callback: (payload) async {
          await _handleSignal(payload, uid, _isCaller);
        },
      );
    }
    await _subscribeChannelWithRetry(topic, uid, _isCaller, isReconnect: true);
    _isChannelDisconnected = false;
  }

  Future<void> _triggerIceRestart({required bool immediate}) async {
    if (_isCleaningUp || _isCleanedUp || !_everConnected) return;
    if (_peerConnection == null || _activeUserId == null) return;

    if (_isIceRestartInProgress) {
      _hasPendingIceRestart = true;
      return;
    }
    if (_iceRestartAttempts >= _maxIceRestartAttempts) {
      _failIceRestart('Koneksi terputus');
      return;
    }

    _iceDisconnectedGraceTimer?.cancel();
    _iceRestartRetryTimer?.cancel();
    _isIceRestartInProgress = true;
    _hasPendingIceRestart = false;
    _iceRestartAttempts++;
    _totalIceRestartsTriggered++;
    _lastIceRestartAt = DateTime.now();
    _notifyQualityHoldOnce('ice_restart');
    onCallStateChange?.call('reconnecting');

    try {
      await _ensureSignalingChannelReady();
      if (_isCleaningUp || _isCleanedUp) return;

      final connection = _peerConnection;
      final uid = _activeUserId;
      if (connection == null || uid == null) return;

      final refreshFn = onRefreshTurnForRestart;
      if (refreshFn == null && !_allowLegacyUnauthenticatedTestHarness) {
        _failIceRestart('Konfigurasi penyegaran relay tidak tersedia');
        return;
      }
      if (refreshFn != null) {
        final refreshed = await refreshFn(connection);
        if (!refreshed && isRelayOnly) {
          _failIceRestart('Relay tidak tersedia');
          return;
        }
      }
      if (_isCaller) {
        _hasReceivedAnswer = false;
        _lastRemoteAnswerSdp = null;
        _remoteDescriptionSet = false;
        _remoteIceUfrag = null;
        _pendingCandidates.clear();
        _pendingCandidateKeys.clear();
        _myLocalCandidates.clear();
        _localCandidateKeys.clear();
        await connection.restartIce();
        final offer = await connection.createOffer({
          'mandatory': {'IceRestart': true},
        });
        final offerData = await _buildSignedSdpPayload(
          sdp: offer.sdp,
          type: offer.type ?? 'offer',
          role: 'offer',
        );
        if (offerData == null) {
          _failIceRestart('Gagal menandatangani ulang panggilan');
          return;
        }
        await connection.setLocalDescription(offer);
        _recordLocalSdpFingerprint(offer.sdp);
        _cachedOffer = offerData;
        _startHandshakeRetry(uid, 'offer', offerData);
        authCoordinator?.markLocalSdpSent();
        onAuthStateUpdated?.call();
        _retransmitLocalCandidates(uid);
      } else {
        // Penerima tidak pernah membuat offer; kirim permintaan restart ke pemanggil.
        await _sendSignal(uid, 'ice_restart_request', {});
      }

      _iceRestartTimeoutTimer?.cancel();
      _iceRestartTimeoutTimer = Timer(_iceRestartAttemptTimeout, () {
        if (_isCleaningUp || _isCleanedUp || !_isIceRestartInProgress) return;
        _isIceRestartInProgress = false;
        final runNow = _hasPendingIceRestart;
        _hasPendingIceRestart = false;
        if (_iceRestartAttempts < _maxIceRestartAttempts) {
          if (runNow) {
            unawaited(_triggerIceRestart(immediate: true));
          } else {
            _iceRestartRetryTimer?.cancel();
            _iceRestartRetryTimer = Timer(_iceRestartRetryDelay, () {
              if (_isCleaningUp || _isCleanedUp) return;
              unawaited(_triggerIceRestart(immediate: true));
            });
          }
        } else {
          _failIceRestart('Koneksi terputus');
        }
      });
    } catch (error) {
      _isIceRestartInProgress = false;
      if (_iceRestartAttempts < _maxIceRestartAttempts) {
        _iceRestartRetryTimer?.cancel();
        _iceRestartRetryTimer = Timer(_iceRestartRetryDelay, () {
          if (_isCleaningUp || _isCleanedUp) return;
          unawaited(_triggerIceRestart(immediate: true));
        });
      } else {
        _failIceRestart('Koneksi terputus');
      }
    }
  }

  void _failIceRestart(String reason) {
    _cancelIceRestartTimers();
    _isIceRestartInProgress = false;
    _hasPendingIceRestart = false;
    onCallStateChange?.call('failed');
    onIceRestartFailed?.call(reason);
  }

  void _cancelIceRestartTimers() {
    _iceDisconnectedGraceTimer?.cancel();
    _iceDisconnectedGraceTimer = null;
    _iceRestartTimeoutTimer?.cancel();
    _iceRestartTimeoutTimer = null;
    _iceRestartRetryTimer?.cancel();
    _iceRestartRetryTimer = null;
  }

  Future<void> _sendSignal(
    String senderId,
    String type,
    Map<String, dynamic> data,
  ) async {
    if (sendSignalOverride != null) {
      await sendSignalOverride!(senderId, type, data);
      return;
    }
    final channel = _channel;
    if (channel == null) {
      return;
    }
    try {
      debugPrint(
        '📤 [WEBRTC_SIGNAL] Mengirim sinyal type=$type (sender: $senderId)',
      );
      await channel.sendBroadcastMessage(
        event: 'signal',
        payload: {
          'sender': senderId,
          'signal_type': type,
          'type': type,
          'data': data,
        },
      );
    } catch (error) {
      _emitError(
        WebRtcSignalingError(
          code: WebRtcSignalingErrorCode.sendSignalFailed,
          isFatal: false,
          message: 'Gagal mengirim sinyal broadcast',
          cause: error,
        ),
      );
    }
  }

  /// Mengirim sinyal `hangup` tanpa membersihkan resource (dipanggil sebelum
  /// status `calls` di DB berubah menjadi terminal agar tetap lolos RLS 198).
  Future<void> sendHangupSignalBestEffort(String myUserId) async {
    if (_isCleaningUp || _isCleanedUp) return;
    try {
      await _sendSignal(myUserId, 'hangup', {});
    } catch (_) {}
  }

  Future<void> hangup(String myUserId) async {
    _retryTimer?.cancel();
    await _sendSignal(myUserId, 'hangup', {});
    await cleanUp();
    if (onHangup != null) {
      onHangup!();
    }
  }

  Future<void> cleanUp() async {
    if (_isCleaningUp || _isCleanedUp) {
      return;
    }
    _isCleaningUp = true;
    _retryTimer?.cancel();
    _cancelIceRestartTimers();
    _isIceRestartInProgress = false;
    _hasPendingIceRestart = false;
    _iceRestartAttempts = 0;
    _totalIceRestartsTriggered = 0;
    _lastIceRestartAt = null;
    _lastIceConnectionState = null;
    _everConnected = false;
    _lastRemoteOfferSdp = null;
    _lastNetworkSignature = null;
    _isChannelDisconnected = false;
    _hasNotifiedHoldForCurrentRestart = false;
    _expectedPeerUserId = null;
    _strictPeerVerification = false;
    onAuthRejected = null;
    onAuthModeChanged = null;
    onAuthStateUpdated = null;
    onLocalTrackEnded = null;

    _pendingCandidates.clear();
    _pendingCandidateKeys.clear();
    _appliedCandidateKeys.clear();
    _myLocalCandidates.clear();
    _localCandidateKeys.clear();
    _cachedOffer = null;
    _cachedAnswer = null;
    _deferredOffer = null;
    _deferredOfferUserId = null;
    _deferredOfferAuthResult = null;
    _hasSeenIncomingAuthEnvelope = false;
    _remoteIceUfrag = null;
    _calleeJoinedAllowed = true;
    _remoteDescriptionSet = false;
    _hasCreatedOffer = false;
    _hasReceivedAnswer = false;
    _lastRemoteAnswerSdp = null;
    _tracksAttached = false;
    _localHostCandidates = 0;
    _localSrflxCandidates = 0;
    _localRelayCandidates = 0;
    _localDtlsFingerprint = null;
    _remoteDtlsFingerprint = null;
    _lastEmittedCombinedFingerprint = null;
    _remoteMicMuted = false;
    _remoteVideoState = CallVideoMediaState.active;
    _currentVideoQualityLevel = 0;
    _isApplyingVideoQuality = false;
    _pendingVideoQualityLevel = null;
    _lastLocalOpusFmtp = null;
    _lastRemoteOpusFmtp = null;
    _lastCodecPreferenceOutcome = CallCodecPreferenceOutcome.notRequested;

    final channel = _channel;
    _channel = null;
    if (channel != null) {
      try {
        await channel.unsubscribe();
      } catch (_) {}
      try {
        await _client.removeChannel(channel);
      } catch (_) {}
    }

    final local = localStream;
    localStream = null;
    if (local != null) {
      for (final track in local.getTracks()) {
        try {
          track.onEnded = null;
        } catch (_) {}
        try {
          await track.stop();
        } catch (_) {}
      }
      try {
        await local.dispose();
      } catch (_) {}
    }

    final remote = remoteStream;
    remoteStream = null;
    if (remote != null) {
      try {
        await remote.dispose();
      } catch (_) {}
    }

    final connection = _peerConnection;
    _peerConnection = null;
    if (connection != null) {
      try {
        connection.onIceCandidate = null;
        connection.onTrack = null;
        connection.onAddStream = null;
        connection.onConnectionState = null;
        connection.onIceConnectionState = null;
        connection.onIceGatheringState = null;
        connection.onSignalingState = null;
        connection.onRenegotiationNeeded = null;
      } catch (_) {}
      try {
        await connection.close();
      } catch (_) {}
      try {
        await connection.dispose();
      } catch (_) {}
    }

    _isCleaningUp = false;
    _isCleanedUp = true;
  }

  void _emitError(Object error) {
    if (!_isCleanedUp && !_isCleaningUp && onError != null) {
      onError!(error);
    }
  }
}
