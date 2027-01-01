import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:logger/logger.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/constants/webrtc_config.dart';

/// Status koneksi SOS live stream.
enum SosStreamState {
  idle,
  initializing,
  waitingForViewer,
  connecting,
  streaming,
  ended,
  error,
}

/// Service WebRTC Signaling khusus untuk SOS Live Streaming (Korban → Guardian).
///
/// Menggunakan kanal private `sos_stream:<sessionId>` dengan otorisasi RLS
/// Supabase Realtime (migrasi 74).
///
/// Peran:
/// - **Broadcaster (Korban)**: Menginisialisasi kamera/mic lokal, mengirim stream ke Guardian.
/// - **Viewer (Guardian)**: Menghubungkan ke stream dan menerima umpan video & audio real-time.
class SosStreamingService {
  final SupabaseClient _client;
  final Map<String, dynamic> _configuration;
  static final Logger _logger = Logger();

  RTCPeerConnection? _peerConnection;
  MediaStream? _localStream;
  MediaStream? _remoteStream;
  RealtimeChannel? _channel;

  final List<RTCIceCandidate> _pendingCandidates = [];
  final List<Map<String, dynamic>> _myLocalCandidates = [];

  bool _isBroadcaster = false;
  bool _remoteDescriptionSet = false;
  bool _hasCreatedOffer = false;
  bool _hasReceivedAnswer = false;
  bool _isCleaningUp = false;
  bool _isCleanedUp = false;
  int _lifecycleGeneration = 0;

  bool _isGenerationActive(int gen) =>
      gen == _lifecycleGeneration && !_isCleaningUp && !_isCleanedUp;

  static const Duration defaultDeniedRecheckCooldown = Duration(seconds: 15);
  static const Duration defaultTransientErrorRetryCooldown =
      Duration(seconds: 3);

  String? _activeSessionId;
  String? _expectedOwnerUserId;
  Set<String> _allowedGuardianIds = <String>{};
  final Map<String, DateTime> _deniedGuardianRetryAfter = <String, DateTime>{};
  final Set<String> _inFlightGuardianChecks = <String>{};
  String? _activeViewerUserId;
  Future<bool> Function(String guardianUserId)? _verifyGuardianAuthorized;
  Future<void>? _inFlightStop;

  @visibleForTesting
  Future<RTCPeerConnection> Function(Map<String, dynamic> configuration)?
  createPeerConnectionOverride;

  @visibleForTesting
  DateTime Function()? clockOverride;

  @visibleForTesting
  Duration deniedRecheckCooldown = defaultDeniedRecheckCooldown;

  @visibleForTesting
  Duration transientErrorRetryCooldown = defaultTransientErrorRetryCooldown;

  DateTime _nowUtc() => (clockOverride?.call() ?? DateTime.now()).toUtc();

  @visibleForTesting
  String? get activeViewerUserId => _activeViewerUserId;

  @visibleForTesting
  Set<String> get recheckedGuardianIdsForTest {
    final now = _nowUtc();
    return Set<String>.unmodifiable(
      _deniedGuardianRetryAfter.entries
          .where((entry) => entry.value.isAfter(now))
          .map((entry) => entry.key),
    );
  }

  @visibleForTesting
  void configureBroadcastForTest({
    required RTCPeerConnection peerConnection,
    required String sessionId,
    Set<String>? allowedGuardianIds,
    Future<bool> Function(String guardianUserId)? verifyGuardianAuthorized,
  }) {
    _isBroadcaster = true;
    _peerConnection = peerConnection;
    _activeSessionId = sessionId.trim();
    _allowedGuardianIds = Set<String>.from(allowedGuardianIds ?? const <String>{});
    _deniedGuardianRetryAfter.clear();
    _inFlightGuardianChecks.clear();
    _activeViewerUserId = null;
    _verifyGuardianAuthorized = verifyGuardianAuthorized;
    _inFlightStop = null;
    _isCleanedUp = false;
    _isCleaningUp = false;
  }

  @visibleForTesting
  void configureViewerForTest({
    required RTCPeerConnection peerConnection,
    required String sessionId,
    required String expectedOwnerUserId,
  }) {
    _isBroadcaster = false;
    _peerConnection = peerConnection;
    _activeSessionId = sessionId.trim();
    _expectedOwnerUserId = expectedOwnerUserId.trim();
    _inFlightStop = null;
    _isCleanedUp = false;
    _isCleaningUp = false;
  }

  @visibleForTesting
  Future<void> handleSignalForTest(
    Map<String, dynamic> payload,
    String myUserId,
  ) => _handleSignal(payload, myUserId);

  Timer? _retryTimer;
  int _retryCount = 0;
  static const int _maxRetries = 6;
  static const Duration _retryInterval = Duration(milliseconds: 1500);

  // ── Callbacks ──
  Function(MediaStream stream)? onLocalStream;
  Function(MediaStream stream)? onRemoteStream;
  Function(SosStreamState state)? onStreamStateChange;
  Function()? onViewerJoined;
  Function()? onViewerLeft;
  Function(Object error)? onError;

  SosStreamingService(this._client, {Map<String, dynamic>? configuration})
      : _configuration = configuration ?? WebRtcConfig.buildIceConfiguration();

  MediaStream? get localStream => _localStream;
  MediaStream? get remoteStream => _remoteStream;
  bool get isBroadcaster => _isBroadcaster;

  // ──────────────────────────────────────────────────────────────────────────
  // 1. Inisialisasi Media Lokal (Broadcaster / Korban)
  // ──────────────────────────────────────────────────────────────────────────

  Future<MediaStream?> initLocalMedia({
    bool audio = true,
    bool video = true,
    bool isFrontCamera = true,
  }) async {
    try {
      final mediaConstraints = <String, dynamic>{
        'audio': audio
            ? {
                'echoCancellation': true,
                'noiseSuppression': true,
                'autoGainControl': true,
              }
            : false,
        'video': video
            ? {
                'mandatory': {
                  'minWidth': '480',
                  'minHeight': '640',
                  'minFrameRate': '15',
                },
                'facingMode': isFrontCamera ? 'user' : 'environment',
                'optional': [],
              }
            : false,
      };

      _localStream = await navigator.mediaDevices.getUserMedia(mediaConstraints);
      onLocalStream?.call(_localStream!);
      return _localStream;
    } catch (e, st) {
      _logger.e('SosStreamingService.initLocalMedia error: $e\n$st');
      onError?.call(e);
      return null;
    }
  }

  // ──────────────────────────────────────────────────────────────────────────
  // 2. Mulai Broadcast (Sisi Korban)
  // ──────────────────────────────────────────────────────────────────────────

  Future<void> startBroadcast({
    required String sessionId,
    required String myUserId,
    Set<String>? allowedGuardianIds,
    Future<bool> Function(String guardianUserId)? verifyGuardianAuthorized,
  }) async {
    final normalizedSessionId = sessionId.trim();
    if (normalizedSessionId.isEmpty) {
      onError?.call(StateError('Identitas sesi SOS tidak valid'));
      onStreamStateChange?.call(SosStreamState.error);
      return;
    }
    final startGen = ++_lifecycleGeneration;
    _isBroadcaster = true;
    _isCleanedUp = false;
    _isCleaningUp = false;
    _remoteDescriptionSet = false;
    _hasCreatedOffer = false;
    _hasReceivedAnswer = false;
    _activeSessionId = normalizedSessionId;
    _expectedOwnerUserId = null;
    _allowedGuardianIds = Set<String>.from(allowedGuardianIds ?? const <String>{});
    _deniedGuardianRetryAfter.clear();
    _inFlightGuardianChecks.clear();
    _activeViewerUserId = null;
    _inFlightStop = null;
    _verifyGuardianAuthorized = verifyGuardianAuthorized ??
        (guardianUserId) => _defaultVerifyGuardianAuthorized(
          ownerId: myUserId,
          guardianId: guardianUserId,
        );
    _pendingCandidates.clear();
    _myLocalCandidates.clear();

    onStreamStateChange?.call(SosStreamState.initializing);

    RTCPeerConnection? localPc;
    RealtimeChannel? localChannel;
    try {
      final pcFactory = createPeerConnectionOverride ?? createPeerConnection;
      localPc = await pcFactory(_configuration);
      if (!_isGenerationActive(startGen)) {
        try {
          await localPc.close();
          await localPc.dispose();
        } catch (_) {}
        return;
      }
      _peerConnection = localPc;
      _setupPeerConnectionListeners(normalizedSessionId, myUserId);

      // Tambahkan track media lokal ke peer connection
      final localStream = _localStream;
      if (localStream != null) {
        for (final track in localStream.getTracks()) {
          if (!_isGenerationActive(startGen)) {
            if (identical(_peerConnection, localPc)) _peerConnection = null;
            try {
              await localPc.close();
              await localPc.dispose();
            } catch (_) {}
            return;
          }
          await localPc.addTrack(track, localStream);
        }
      }

      if (!_isGenerationActive(startGen)) {
        if (identical(_peerConnection, localPc)) _peerConnection = null;
        try {
          await localPc.close();
          await localPc.dispose();
        } catch (_) {}
        return;
      }

      // Kanal private sos_stream:<sessionId>
      final channelTopic = 'sos_stream:$normalizedSessionId';
      localChannel = _client.channel(
        channelTopic,
        opts: const RealtimeChannelConfig(private: true),
      );
      _channel = localChannel;

      localChannel.onBroadcast(
        event: 'sos_signal',
        callback: (payload) {
          if (!_isGenerationActive(startGen)) return;
          _handleSignal(payload, myUserId);
        },
      );

      final capturedChannel = localChannel;
      localChannel.subscribe((status, [error]) {
        if (!_isGenerationActive(startGen)) {
          try {
            unawaited(_client.removeChannel(capturedChannel));
          } catch (_) {}
          return;
        }
        if (status == RealtimeSubscribeStatus.subscribed) {
          _logger.i('SosStreaming: Broadcaster terhubung ke $channelTopic');
          onStreamStateChange?.call(SosStreamState.waitingForViewer);

          // Beritahu bahwa korban siap broadcast
          unawaited(
            _broadcastSignal(normalizedSessionId, myUserId, 'victim_ready', {}),
          );
        } else if (status == RealtimeSubscribeStatus.channelError) {
          _logger.e('SosStreaming: Gagal subscribe kanal: $error');
          onError?.call(error ?? 'Kanal SOS stream error');
        }
      });
    } catch (e, st) {
      if (!_isGenerationActive(startGen)) {
        if (localChannel != null) {
          try {
            await _client.removeChannel(localChannel);
          } catch (_) {}
        }
        if (localPc != null) {
          try {
            await localPc.close();
            await localPc.dispose();
          } catch (_) {}
        }
        return;
      }
      _logger.e('SosStreamingService.startBroadcast error: $e\n$st');
      onError?.call(e);
      onStreamStateChange?.call(SosStreamState.error);
    }
  }

  // ──────────────────────────────────────────────────────────────────────────
  // 3. Bergabung ke Stream (Sisi Guardian)
  // ──────────────────────────────────────────────────────────────────────────

  Future<void> joinStream({
    required String sessionId,
    required String myUserId,
    required String expectedOwnerUserId,
  }) async {
    final normalizedSessionId = sessionId.trim();
    final normalizedOwnerId = expectedOwnerUserId.trim();
    if (normalizedSessionId.isEmpty || normalizedOwnerId.isEmpty) {
      onError?.call(StateError('Identitas sesi atau pemilik SOS tidak valid'));
      onStreamStateChange?.call(SosStreamState.error);
      return;
    }
    _isBroadcaster = false;
    _isCleanedUp = false;
    _isCleaningUp = false;
    _remoteDescriptionSet = false;
    _hasCreatedOffer = false;
    _hasReceivedAnswer = false;
    _activeSessionId = normalizedSessionId;
    _expectedOwnerUserId = normalizedOwnerId;
    _allowedGuardianIds = <String>{};
    _deniedGuardianRetryAfter.clear();
    _inFlightGuardianChecks.clear();
    _activeViewerUserId = null;
    _inFlightStop = null;
    _verifyGuardianAuthorized = null;
    _pendingCandidates.clear();
    _myLocalCandidates.clear();

    onStreamStateChange?.call(SosStreamState.connecting);

    try {
      final pcFactory = createPeerConnectionOverride ?? createPeerConnection;
      _peerConnection = await pcFactory(_configuration);
      _setupPeerConnectionListeners(normalizedSessionId, myUserId);

      final channelTopic = 'sos_stream:$normalizedSessionId';
      _channel = _client.channel(
        channelTopic,
        opts: const RealtimeChannelConfig(private: true),
      );

      _channel!.onBroadcast(
        event: 'sos_signal',
        callback: (payload) => _handleSignal(payload, myUserId),
      );

      _channel!.subscribe((status, [error]) {
        if (status == RealtimeSubscribeStatus.subscribed) {
          _logger.i('SosStreaming: Guardian terhubung ke $channelTopic');

          // Kirim sinyal guardian_joined dengan retry
          _startHandshakeRetry(
            normalizedSessionId,
            myUserId,
            'guardian_joined',
            {},
          );
        } else if (status == RealtimeSubscribeStatus.channelError) {
          _logger.e('SosStreaming: Gagal subscribe kanal: $error');
          onError?.call(error ?? 'Kanal SOS stream error');
        }
      });
    } catch (e, st) {
      _logger.e('SosStreamingService.joinStream error: $e\n$st');
      onError?.call(e);
      onStreamStateChange?.call(SosStreamState.error);
    }
  }

  // ──────────────────────────────────────────────────────────────────────────
  // 4. Manajemen Sinyal & Negosiasi SDP
  // ──────────────────────────────────────────────────────────────────────────

  void _setupPeerConnectionListeners(String sessionId, String myUserId) {
    _peerConnection!.onIceCandidate = (candidate) {
      if (candidate.candidate != null && candidate.candidate!.isNotEmpty) {
        final candidateMap = {
          'candidate': candidate.candidate,
          'sdpMid': candidate.sdpMid,
          'sdpMLineIndex': candidate.sdpMLineIndex,
        };
        _myLocalCandidates.add(candidateMap);
        unawaited(
          _broadcastSignal(sessionId, myUserId, 'candidate', candidateMap),
        );
      }
    };

    _peerConnection!.onTrack = (event) {
      if (event.streams.isNotEmpty) {
        _remoteStream = event.streams[0];
        onRemoteStream?.call(_remoteStream!);
        onStreamStateChange?.call(SosStreamState.streaming);
      }
    };

    _peerConnection!.onConnectionState = (state) {
      _logger.i('SosStreaming ConnectionState: $state');
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        onStreamStateChange?.call(SosStreamState.streaming);
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        onStreamStateChange?.call(SosStreamState.ended);
      }
    };
  }

  Future<bool> _defaultVerifyGuardianAuthorized({
    required String ownerId,
    required String guardianId,
  }) async {
    final nowUtc = _nowUtc();
    final nowIso = nowUtc.toIso8601String();
    final row = await _client
        .from('guardians')
        .select('status, expires_at, permissions')
        .eq('owner_id', ownerId)
        .eq('guardian_id', guardianId)
        .eq('status', 'active')
        .or('expires_at.is.null,expires_at.gt.$nowIso')
        .maybeSingle();
    if (row == null) return false;
    final rawExpiry = row['expires_at'] as String?;
    if (rawExpiry != null) {
      final expiresAt = DateTime.tryParse(rawExpiry);
      if (expiresAt == null || !expiresAt.toUtc().isAfter(nowUtc)) {
        return false;
      }
    }
    final perms = row['permissions'];
    return perms is Map && (perms['video'] == true || perms['mic'] == true);
  }

  static String? _asNonEmptyString(dynamic value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  Future<void> _handleSignal(Map<String, dynamic> payload, String myUserId) async {
    String? type;
    try {
      final senderId = _asNonEmptyString(payload['sender_id']);
      if (senderId == null || senderId == myUserId) {
        return; // Abaikan pengirim kosong/tidak valid/pesan sendiri
      }

      final sessionId = _asNonEmptyString(payload['session_id']);
      final activeSessionId = _activeSessionId;
      if (sessionId == null ||
          activeSessionId == null ||
          sessionId != activeSessionId) {
        _logger.w('SosStreaming: Menolak sinyal dengan session_id tidak cocok.');
        return;
      }

      final rawSignalType = payload['signal_type'];
      final rawType = payload['type'];
      type = _asNonEmptyString(rawSignalType) ??
          (rawType != 'broadcast' ? _asNonEmptyString(rawType) : null);
      if (type == null) {
        return;
      }

      final rawData = payload['data'];
      final data = rawData is Map
          ? Map<String, dynamic>.from(rawData)
          : <String, dynamic>{};

      if (!_isBroadcaster) {
        if (_expectedOwnerUserId == null || senderId != _expectedOwnerUserId) {
          _logger.w('SosStreaming: Viewer menolak sinyal dari non-pemilik: $senderId');
          return;
        }
      } else {
        if (_activeViewerUserId != null && senderId != _activeViewerUserId) {
          _logger.w('SosStreaming: Broadcaster menolak sinyal dari non-viewer aktif: $senderId');
          return;
        }
        if (type == 'guardian_joined') {
          if (!_allowedGuardianIds.contains(senderId)) {
            if (_inFlightGuardianChecks.contains(senderId)) {
              _logger.w('SosStreaming: Abaikan retry guardian_joined (re-check sedang berjalan): $senderId');
              return;
            }
            final retryAfter = _deniedGuardianRetryAfter[senderId];
            if (retryAfter != null && _nowUtc().isBefore(retryAfter)) {
              _logger.w('SosStreaming: Abaikan retry guardian_joined (cooldown aktif): $senderId');
              return;
            }
            final verifier = _verifyGuardianAuthorized;
            if (verifier == null) {
              _deniedGuardianRetryAfter[senderId] =
                  _nowUtc().add(deniedRecheckCooldown);
              return;
            }
            _inFlightGuardianChecks.add(senderId);
            bool authorized = false;
            bool transientError = false;
            try {
              authorized = await verifier(senderId);
            } catch (e) {
              transientError = true;
              _logger.w(
                'SosStreaming: Re-check guardian error sesaat (akan dicoba ulang): $senderId ($e)',
              );
            } finally {
              _inFlightGuardianChecks.remove(senderId);
            }
            // Cek ulang status lifecycle & viewer lock pasca-await (tutup race).
            if (_isCleaningUp ||
                _isCleanedUp ||
                _activeSessionId != activeSessionId ||
                (_activeViewerUserId != null && _activeViewerUserId != senderId)) {
              return;
            }
            if (!authorized) {
              final cooldown = transientError
                  ? transientErrorRetryCooldown
                  : deniedRecheckCooldown;
              _deniedGuardianRetryAfter[senderId] = _nowUtc().add(cooldown);
              _logger.w(
                'SosStreaming: Menolak guardian_joined (${transientError ? "error sesaat" : "belum berizin"}), cooldown ${cooldown.inSeconds}s: $senderId',
              );
              return;
            }
            _deniedGuardianRetryAfter.remove(senderId);
            _allowedGuardianIds.add(senderId);
          }
          _activeViewerUserId ??= senderId;
          if (_activeViewerUserId != senderId) {
            return;
          }
        } else if (_activeViewerUserId == null || senderId != _activeViewerUserId) {
          _logger.w('SosStreaming: Broadcaster menolak sinyal $type sebelum viewer sah terkunci: $senderId');
          return;
        }
      }

      if (_isCleaningUp || _isCleanedUp) return;

      _logger.i('SosStreaming received signal: $type from $senderId');

      switch (type) {
        case 'victim_ready':
          if (!_isBroadcaster) {
            _startHandshakeRetry(sessionId, myUserId, 'guardian_joined', {});
          }
          break;

        case 'guardian_joined':
          if (_isBroadcaster) {
            onViewerJoined?.call();
            await _createAndSendOffer(sessionId, myUserId);
          }
          break;

        case 'offer':
          if (!_isBroadcaster) {
            _retryTimer?.cancel();
            final sdp = data['sdp'] is String ? data['sdp'] as String : null;
            if (sdp != null) {
              final description = RTCSessionDescription(sdp, 'offer');
              await _peerConnection!.setRemoteDescription(description);
              _remoteDescriptionSet = true;
              await _flushPendingCandidates();

              // Buat dan kirim answer
              final answer = await _peerConnection!.createAnswer();
              await _peerConnection!.setLocalDescription(answer);
              unawaited(
                _broadcastSignal(sessionId, myUserId, 'answer', {'sdp': answer.sdp}),
              );
              _retransmitLocalCandidates(sessionId, myUserId);
            }
          }
          break;

        case 'answer':
          if (_isBroadcaster) {
            _retryTimer?.cancel();
            _hasReceivedAnswer = true;
            final sdp = data['sdp'] is String ? data['sdp'] as String : null;
            if (sdp != null) {
              final description = RTCSessionDescription(sdp, 'answer');
              await _peerConnection!.setRemoteDescription(description);
              _remoteDescriptionSet = true;
              await _flushPendingCandidates();
              onStreamStateChange?.call(SosStreamState.streaming);
            }
          }
          break;

        case 'candidate':
          final candidateStr =
              data['candidate'] is String ? data['candidate'] as String : null;
          final sdpMid =
              data['sdpMid'] is String ? data['sdpMid'] as String : null;
          final sdpMLineIndex =
              data['sdpMLineIndex'] is int ? data['sdpMLineIndex'] as int : null;

          if (candidateStr != null) {
            final candidate = RTCIceCandidate(candidateStr, sdpMid, sdpMLineIndex);
            if (_remoteDescriptionSet && _peerConnection != null) {
              await _peerConnection!.addCandidate(candidate);
            } else {
              _pendingCandidates.add(candidate);
            }
          }
          break;

        case 'stream_ended':
          _activeViewerUserId = null;
          onViewerLeft?.call();
          onStreamStateChange?.call(SosStreamState.ended);
          await cleanUp();
          break;
      }
    } catch (e, st) {
      _logger.e('SosStreaming._handleSignal error ($type): $e\n$st');
    }
  }

  Future<void> _createAndSendOffer(String sessionId, String myUserId) async {
    if (_hasCreatedOffer && _remoteDescriptionSet) {
      _retransmitLocalCandidates(sessionId, myUserId);
      return;
    }

    try {
      final offer = await _peerConnection!.createOffer();
      await _peerConnection!.setLocalDescription(offer);
      _hasCreatedOffer = true;

      _startHandshakeRetry(sessionId, myUserId, 'offer', {'sdp': offer.sdp});
      _retransmitLocalCandidates(sessionId, myUserId);
    } catch (e) {
      _logger.e('SosStreaming._createAndSendOffer error: $e');
    }
  }

  void _startHandshakeRetry(
    String sessionId,
    String myUserId,
    String type,
    Map<String, dynamic> data,
  ) {
    _retryTimer?.cancel();
    _retryCount = 0;

    unawaited(_broadcastSignal(sessionId, myUserId, type, data));

    _retryTimer = Timer.periodic(_retryInterval, (timer) {
      _retryCount++;

      if (type == 'guardian_joined' && (_hasCreatedOffer || _remoteDescriptionSet)) {
        timer.cancel();
        return;
      }
      if (type == 'offer' && _hasReceivedAnswer) {
        timer.cancel();
        return;
      }

      if (_retryCount >= _maxRetries) {
        timer.cancel();
        return;
      }

      unawaited(_broadcastSignal(sessionId, myUserId, type, data));
    });
  }

  Future<void> _flushPendingCandidates() async {
    for (final candidate in _pendingCandidates) {
      try {
        await _peerConnection?.addCandidate(candidate);
      } catch (e) {
        _logger.w('SosStreaming: Gagal flush pending candidate: $e');
      }
    }
    _pendingCandidates.clear();
  }

  void _retransmitLocalCandidates(String sessionId, String myUserId) {
    for (final candidateMap in _myLocalCandidates) {
      unawaited(_broadcastSignal(sessionId, myUserId, 'candidate', candidateMap));
    }
  }

  Future<void> _broadcastSignal(
    String sessionId,
    String myUserId,
    String type,
    Map<String, dynamic> data, {
    Duration? timeout,
  }) async {
    final channel = _channel;
    if (channel == null) return;
    try {
      final future = channel.sendBroadcastMessage(
        event: 'sos_signal',
        payload: {
          'session_id': sessionId.trim(),
          'sender_id': myUserId,
          'signal_type': type,
          'type': type,
          'data': data,
          'timestamp': DateTime.now().millisecondsSinceEpoch,
        },
      );
      if (timeout != null) {
        await future.timeout(timeout);
      } else {
        await future;
      }
    } catch (e) {
      _logger.w('SosStreaming: Gagal broadcast signal $type: $e');
    }
  }

  // ──────────────────────────────────────────────────────────────────────────
  // 5. Kontrol Kamera & Mic (Broadcaster)
  // ──────────────────────────────────────────────────────────────────────────

  Future<bool?> switchCamera() async {
    if (_localStream == null) return null;
    final videoTracks = _localStream!.getVideoTracks();
    if (videoTracks.isEmpty) return null;
    return Helper.switchCamera(videoTracks[0]);
  }

  void setMicrophoneEnabled(bool enabled) {
    if (_localStream == null) return;
    for (final track in _localStream!.getAudioTracks()) {
      track.enabled = enabled;
    }
  }

  void setCameraEnabled(bool enabled) {
    if (_localStream == null) return;
    for (final track in _localStream!.getVideoTracks()) {
      track.enabled = enabled;
    }
  }

  // ──────────────────────────────────────────────────────────────────────────
  // 6. Cleanup (Idempoten)
  // ──────────────────────────────────────────────────────────────────────────

  Future<void> stopStream(String sessionId, String myUserId) {
    // K9b/K9c: batalkan startBroadcast in-flight seketika sebelum await stream_ended.
    ++_lifecycleGeneration;
    final existing = _inFlightStop;
    if (existing != null) return existing;
    late final Future<void> stopFuture;
    stopFuture = () async {
      try {
        await _broadcastSignal(
          sessionId.trim(),
          myUserId,
          'stream_ended',
          {},
          timeout: const Duration(milliseconds: 800),
        );
        await cleanUp();
      } finally {
        if (identical(_inFlightStop, stopFuture)) {
          _inFlightStop = null;
        }
      }
    }();
    _inFlightStop = stopFuture;
    return stopFuture;
  }

  Future<void> cleanUp() async {
    // K9c: naikkan generasi SEBELUM return dini agar startBroadcast yang sedang
    // tertahan di await tetap dibatalkan meski PC/channel belum terisi atau
    // cleanUp sebelumnya sudah selesai.
    ++_lifecycleGeneration;
    if (_isCleaningUp || _isCleanedUp) return;
    _isCleaningUp = true;

    _retryTimer?.cancel();
    _retryTimer = null;
    _activeViewerUserId = null;
    _activeSessionId = null;
    _expectedOwnerUserId = null;
    _allowedGuardianIds.clear();
    _deniedGuardianRetryAfter.clear();
    _inFlightGuardianChecks.clear();
    _verifyGuardianAuthorized = null;
    _pendingCandidates.clear();
    _myLocalCandidates.clear();

    if (_channel != null) {
      try {
        await _client.removeChannel(_channel!);
      } catch (_) {}
      _channel = null;
    }

    if (_localStream != null) {
      for (final track in _localStream!.getTracks()) {
        try {
          track.stop();
        } catch (_) {}
      }
      try {
        await _localStream!.dispose();
      } catch (_) {}
      _localStream = null;
    }

    if (_remoteStream != null) {
      for (final track in _remoteStream!.getTracks()) {
        try {
          track.stop();
        } catch (_) {}
      }
      try {
        await _remoteStream!.dispose();
      } catch (_) {}
      _remoteStream = null;
    }

    if (_peerConnection != null) {
      try {
        await _peerConnection!.close();
        await _peerConnection!.dispose();
      } catch (_) {}
      _peerConnection = null;
    }

    _isCleaningUp = false;
    _isCleanedUp = true;
    _logger.i('SosStreamingService: Selesai dibersihkan.');
  }
}
