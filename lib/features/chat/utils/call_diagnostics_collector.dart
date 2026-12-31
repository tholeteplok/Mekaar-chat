import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

/// Ringkasan codec hasil join `codecId` ke laporan `codec` WebRTC.
@immutable
class CallCodecDiagnostics {
  final String kind;
  final String? mimeType;
  final int? payloadType;
  final int? clockRate;
  final int? channels;
  final String? sdpFmtpLine;

  const CallCodecDiagnostics({
    required this.kind,
    this.mimeType,
    this.payloadType,
    this.clockRate,
    this.channels,
    this.sdpFmtpLine,
  });
}

/// Statistik video arah kirim (`outbound-rtp`).
@immutable
class CallOutboundVideoDiagnostics {
  final double? bitrateKbps;
  final int? frameWidth;
  final int? frameHeight;
  final double? framesPerSecond;
  final int? framesEncoded;
  final int? retransmittedPacketsSent;
  final int? nackCount;
  final int? pliCount;
  final int? firCount;
  final String? qualityLimitationReason;
  final String? encoderImplementation;

  const CallOutboundVideoDiagnostics({
    this.bitrateKbps,
    this.frameWidth,
    this.frameHeight,
    this.framesPerSecond,
    this.framesEncoded,
    this.retransmittedPacketsSent,
    this.nackCount,
    this.pliCount,
    this.firCount,
    this.qualityLimitationReason,
    this.encoderImplementation,
  });
}

/// Statistik video arah terima (`inbound-rtp`).
@immutable
class CallInboundVideoDiagnostics {
  final double? bitrateKbps;
  final int? frameWidth;
  final int? frameHeight;
  final double? framesPerSecond;
  final int? framesDecoded;
  final int? framesDropped;
  final int? freezeCount;
  final double? totalFreezesDurationSec;
  final double? avgJitterBufferDelayMs;
  final int? nackCount;
  final int? pliCount;
  final int? firCount;
  final int? keyFramesDecoded;
  final String? decoderImplementation;

  const CallInboundVideoDiagnostics({
    this.bitrateKbps,
    this.frameWidth,
    this.frameHeight,
    this.framesPerSecond,
    this.framesDecoded,
    this.framesDropped,
    this.freezeCount,
    this.totalFreezesDurationSec,
    this.avgJitterBufferDelayMs,
    this.nackCount,
    this.pliCount,
    this.firCount,
    this.keyFramesDecoded,
    this.decoderImplementation,
  });
}

/// Statistik `remote-inbound-rtp` (umpan balik RTCP penerima untuk arah kirim).
@immutable
class CallRemoteInboundDiagnostics {
  final double? fractionLost;
  final double? rttMs;
  final double? jitterMs;

  const CallRemoteInboundDiagnostics({
    this.fractionLost,
    this.rttMs,
    this.jitterMs,
  });
}

/// Ringkasan `candidate-pair` terpilih tanpa field alamat IP, port, atau URL.
@immutable
class CallSelectedPairDiagnostics {
  final String? localCandidateType;
  final String? remoteCandidateType;
  final String? protocol;
  final String? relayProtocol;
  final double? currentRoundTripTimeMs;
  final double? availableOutgoingBitrateKbps;
  final double? availableIncomingBitrateKbps;

  const CallSelectedPairDiagnostics({
    this.localCandidateType,
    this.remoteCandidateType,
    this.protocol,
    this.relayProtocol,
    this.currentRoundTripTimeMs,
    this.availableOutgoingBitrateKbps,
    this.availableIncomingBitrateKbps,
  });
}

/// Satu catatan transisi tangga kualitas video (ring buffer terbatas).
@immutable
class CallLadderTransitionEvent {
  final int elapsedSec;
  final int fromLevel;
  final int toLevel;
  final String reason;

  const CallLadderTransitionEvent({
    required this.elapsedSec,
    required this.fromLevel,
    required this.toLevel,
    required this.reason,
  });
}

/// Snapshot ringkasan diagnostik panggilan WebRTC yang sepenuhnya efemeral di memori.
@immutable
class CallDiagnosticsSnapshot {
  final CallCodecDiagnostics? videoOutboundCodec;
  final CallCodecDiagnostics? videoInboundCodec;
  final CallCodecDiagnostics? audioOutboundCodec;
  final CallCodecDiagnostics? audioInboundCodec;
  final CallOutboundVideoDiagnostics? outboundVideo;
  final CallInboundVideoDiagnostics? inboundVideo;
  final CallRemoteInboundDiagnostics? remoteInboundVideo;
  final CallRemoteInboundDiagnostics? remoteInboundAudio;
  final CallSelectedPairDiagnostics? selectedPair;
  final String turnSource;
  final String turnFetchOutcome;
  final int? turnFetchMs;
  final bool turnPrewarmJoined;
  final bool relayOnly;
  final String captureProfile;
  final String? degradationPreference;
  final String? codecPreference;
  final String? localOpusFmtp;
  final String? remoteOpusFmtp;
  final int currentLadderLevel;
  final int? connectedElapsedSec;
  final int iceRestartCount;
  final int? lastIceRestartElapsedSec;
  final bool dataSaverEnabled;
  final int? remoteQualityCapKbps;
  final int remoteQualityRequestsSent;
  final int remoteQualityRequestsReceived;
  final List<CallLadderTransitionEvent> transitions;
  final int totalLadderTransitions;
  final int avgRttMs;
  final int avgLossPctX10;
  final int avgJitterMs;
  final int maxFreezeCount;

  const CallDiagnosticsSnapshot({
    this.videoOutboundCodec,
    this.videoInboundCodec,
    this.audioOutboundCodec,
    this.audioInboundCodec,
    this.outboundVideo,
    this.inboundVideo,
    this.remoteInboundVideo,
    this.remoteInboundAudio,
    this.selectedPair,
    this.turnSource = 'unknown',
    this.turnFetchOutcome = 'unknown',
    this.turnFetchMs,
    this.turnPrewarmJoined = false,
    this.relayOnly = false,
    this.captureProfile = 'unknown',
    this.degradationPreference,
    this.codecPreference,
    this.localOpusFmtp,
    this.remoteOpusFmtp,
    this.currentLadderLevel = 0,
    this.connectedElapsedSec,
    this.iceRestartCount = 0,
    this.lastIceRestartElapsedSec,
    this.dataSaverEnabled = false,
    this.remoteQualityCapKbps,
    this.remoteQualityRequestsSent = 0,
    this.remoteQualityRequestsReceived = 0,
    this.transitions = const <CallLadderTransitionEvent>[],
    this.totalLadderTransitions = 0,
    this.avgRttMs = 0,
    this.avgLossPctX10 = 0,
    this.avgJitterMs = 0,
    this.maxFreezeCount = 0,
  });
}

/// Kolektor diagnostik panggilan video efemeral (100% lokal di memori).
/// Tidak pernah mengirim metadata ke server, tidak menulis ke disk, dan tidak
/// menyimpan alamat IP, port, isi SDP penuh, atau identitas pengguna/ruang.
class CallDiagnosticsCollector {
  /// Mengklasifikasikan pasangan kandidat terpilih berdasarkan kandidat **lokal**.
  /// Kandidat remote `relay` sendirian tidak membuktikan Anti-IP Leak lokal.
  static String classifySelectedCandidateType(
    CallSelectedPairDiagnostics? pair,
  ) {
    final local = pair?.localCandidateType?.trim().toLowerCase();
    switch (local) {
      case 'relay':
      case 'host':
      case 'srflx':
      case 'prflx':
        return local!;
      default:
        return 'unknown';
    }
  }

  final DateTime Function() _clock;
  final int _maxTransitions;

  DateTime? _sessionStartedAt;
  DateTime? _connectedAt;
  DateTime? _lastIceRestartAt;
  int _iceRestartCount = 0;
  int _statsGeneration = 0;

  int get currentGeneration => _statsGeneration;

  String _turnSource = 'unknown';
  String _turnFetchOutcome = 'unknown';
  int? _turnFetchMs;
  bool _turnPrewarmJoined = false;
  bool _relayOnly = false;
  String _captureProfile = 'unknown';
  String? _degradationPreference;
  String? _codecPreference;
  String? _localOpusFmtp;
  String? _remoteOpusFmtp;
  int _currentLadderLevel = 0;
  bool _dataSaverEnabled = false;
  int? _remoteQualityCapKbps;
  int _remoteQualityRequestsSent = 0;
  int _remoteQualityRequestsReceived = 0;
  int _totalLadderTransitions = 0;
  double _rttSumMs = 0;
  int _rttSamples = 0;
  double _lossPctSum = 0;
  int _lossSamples = 0;
  double _jitterSumMs = 0;
  int _jitterSamples = 0;
  int _maxFreezeCount = 0;

  final List<CallLadderTransitionEvent> _transitions =
      <CallLadderTransitionEvent>[];

  // Baseline delta outbound video
  int? _prevOutboundVideoSsrc;
  int? _prevOutboundVideoTsMs;
  int? _prevOutboundBytesSent;

  // Baseline delta inbound video
  int? _prevInboundVideoSsrc;
  int? _prevInboundVideoTsMs;
  int? _prevInboundBytesReceived;
  double? _prevInboundJitterBufferDelaySec;
  int? _prevInboundJitterBufferEmitted;

  CallDiagnosticsSnapshot _latest = const CallDiagnosticsSnapshot();

  CallDiagnosticsCollector({
    DateTime Function()? clock,
    int maxTransitions = 20,
  }) : _clock = clock ?? DateTime.now,
       _maxTransitions = maxTransitions < 1 ? 1 : maxTransitions;

  int get _computedAvgRttMs =>
      _rttSamples > 0 ? (_rttSumMs / _rttSamples).round() : 0;
  int get _computedAvgLossPctX10 =>
      _lossSamples > 0 ? ((_lossPctSum / _lossSamples) * 10).round() : 0;
  int get _computedAvgJitterMs =>
      _jitterSamples > 0 ? (_jitterSumMs / _jitterSamples).round() : 0;

  CallDiagnosticsSnapshot get latestSnapshot => _latest;

  void recordSessionContext({
    required String turnSource,
    required String turnFetchOutcome,
    int? turnFetchMs,
    bool turnPrewarmJoined = false,
    required bool relayOnly,
    required String captureProfile,
  }) {
    _sessionStartedAt ??= _clock();
    _turnSource = turnSource;
    _turnFetchOutcome = turnFetchOutcome;
    _turnFetchMs = turnFetchMs;
    _turnPrewarmJoined = turnPrewarmJoined;
    _relayOnly = relayOnly;
    _captureProfile = captureProfile;
    _rebuildMetadataSnapshot();
  }

  void recordConnected() {
    _sessionStartedAt ??= _clock();
    _connectedAt ??= _clock();
    _rebuildMetadataSnapshot();
  }

  void recordIceRestart({
    required int totalAttempts,
    DateTime? timestamp,
  }) {
    _sessionStartedAt ??= _clock();
    final restarted = totalAttempts > _iceRestartCount;
    if (totalAttempts >= 0) {
      _iceRestartCount = totalAttempts;
    }
    if (timestamp != null) {
      _lastIceRestartAt = timestamp;
    }
    if (restarted) {
      _statsGeneration++;
      // Bersihkan pair lama agar laporan tidak memakai bukti relay basi pasca-restart.
      _rebuildMetadataSnapshot(clearSelectedPair: true);
      return;
    }
    _rebuildMetadataSnapshot();
  }

  void recordLadderTransition({
    required int fromLevel,
    required int toLevel,
    required String reason,
  }) {
    _sessionStartedAt ??= _clock();
    _currentLadderLevel = toLevel;
    _totalLadderTransitions++;
    final elapsedSec = _elapsedFromAnchorSec();
    _transitions.add(
      CallLadderTransitionEvent(
        elapsedSec: elapsedSec,
        fromLevel: fromLevel,
        toLevel: toLevel,
        reason: reason,
      ),
    );
    while (_transitions.length > _maxTransitions) {
      _transitions.removeAt(0);
    }
    _rebuildMetadataSnapshot();
  }

  void setDegradationPreference(String? preference) {
    _degradationPreference = (preference != null && preference.isNotEmpty)
        ? preference
        : null;
    _rebuildMetadataSnapshot();
  }

  /// Ringkasan efemeral preferensi codec, mis. `vp8_first:applied`.
  void setCodecPreference(String? summary) {
    _codecPreference = (summary != null && summary.isNotEmpty) ? summary : null;
    _rebuildMetadataSnapshot();
  }

  void setOpusFmtp({String? local, String? remote}) {
    if (local != null && local.isNotEmpty) {
      _localOpusFmtp = local;
    }
    if (remote != null && remote.isNotEmpty) {
      _remoteOpusFmtp = remote;
    }
    _rebuildMetadataSnapshot();
  }

  void setDataSaverEnabled(bool enabled) {
    _dataSaverEnabled = enabled;
    _rebuildMetadataSnapshot();
  }

  void recordRemoteQualityCap(
    int? maxBitrateKbps, {
    bool receivedNew = false,
  }) {
    if (receivedNew) {
      _remoteQualityRequestsReceived++;
    }
    _remoteQualityCapKbps = maxBitrateKbps;
    _rebuildMetadataSnapshot();
  }

  void recordLocalQualityRequestSent() {
    _remoteQualityRequestsSent++;
    _rebuildMetadataSnapshot();
  }

  void reset() {
    _sessionStartedAt = null;
    _connectedAt = null;
    _lastIceRestartAt = null;
    _iceRestartCount = 0;
    _turnSource = 'unknown';
    _turnFetchOutcome = 'unknown';
    _turnFetchMs = null;
    _turnPrewarmJoined = false;
    _relayOnly = false;
    _captureProfile = 'unknown';
    _degradationPreference = null;
    _codecPreference = null;
    _localOpusFmtp = null;
    _remoteOpusFmtp = null;
    _currentLadderLevel = 0;
    _dataSaverEnabled = false;
    _remoteQualityCapKbps = null;
    _remoteQualityRequestsSent = 0;
    _remoteQualityRequestsReceived = 0;
    _totalLadderTransitions = 0;
    _rttSumMs = 0;
    _rttSamples = 0;
    _lossPctSum = 0;
    _lossSamples = 0;
    _jitterSumMs = 0;
    _jitterSamples = 0;
    _maxFreezeCount = 0;
    _transitions.clear();
    _prevOutboundVideoSsrc = null;
    _prevOutboundVideoTsMs = null;
    _prevOutboundBytesSent = null;
    _prevInboundVideoSsrc = null;
    _prevInboundVideoTsMs = null;
    _prevInboundBytesReceived = null;
    _prevInboundJitterBufferDelaySec = null;
    _prevInboundJitterBufferEmitted = null;
    _latest = const CallDiagnosticsSnapshot();
  }

  /// Mengolah daftar [StatsReport] WebRTC dari titik `getStats()` tunggal.
  /// Hanya membaca field teknis aman; field IP/port/URL tidak pernah disimpan.
  /// Jika [expectedGeneration] berbeda dari generasi aktif (mis. setelah ICE restart),
  /// sampel basi dibuang agar `selectedPair` yang sudah dikosongkan tidak hidup lagi.
  CallDiagnosticsSnapshot ingestStats(
    List<StatsReport> reports, {
    int? fallbackTimestampMs,
    int? expectedGeneration,
  }) {
    if (expectedGeneration != null && expectedGeneration != _statsGeneration) {
      return _latest;
    }
    _sessionStartedAt ??= _clock();
    final nowMs = fallbackTimestampMs ?? _clock().millisecondsSinceEpoch;

    final codecsById = <String, Map<dynamic, dynamic>>{};
    final localCandidatesById = <String, Map<dynamic, dynamic>>{};
    final remoteCandidatesById = <String, Map<dynamic, dynamic>>{};
    String? transportSelectedPairId;

    for (final report in reports) {
      switch (report.type) {
        case 'codec':
          codecsById[report.id] = report.values;
          break;
        case 'local-candidate':
          localCandidatesById[report.id] = report.values;
          break;
        case 'remote-candidate':
          remoteCandidatesById[report.id] = report.values;
          break;
        case 'transport':
          final pairId = report.values['selectedCandidatePairId']?.toString();
          if (pairId != null && pairId.isNotEmpty) {
            transportSelectedPairId = pairId;
          }
          break;
      }
    }

    Map<dynamic, dynamic>? outboundVideoValues;
    double outboundVideoTsRaw = 0;
    Map<dynamic, dynamic>? outboundAudioValues;
    Map<dynamic, dynamic>? inboundVideoValues;
    double inboundVideoTsRaw = 0;
    Map<dynamic, dynamic>? inboundAudioValues;
    Map<dynamic, dynamic>? remoteInboundVideoValues;
    Map<dynamic, dynamic>? remoteInboundAudioValues;

    Map<dynamic, dynamic>? bestPair;
    int bestPairPriority = -1;

    for (final report in reports) {
      final values = report.values;
      final kind = (values['kind'] ?? values['mediaType'])?.toString();
      switch (report.type) {
        case 'outbound-rtp':
          if (kind == 'video') {
            outboundVideoValues = values;
            outboundVideoTsRaw = report.timestamp;
          } else if (kind == 'audio') {
            outboundAudioValues = values;
          }
          break;
        case 'inbound-rtp':
          if (kind == 'video') {
            inboundVideoValues = values;
            inboundVideoTsRaw = report.timestamp;
          } else if (kind == 'audio') {
            inboundAudioValues = values;
          }
          break;
        case 'remote-inbound-rtp':
          if (kind == 'video') {
            remoteInboundVideoValues = values;
          } else if (kind == 'audio') {
            remoteInboundAudioValues = values;
          }
          break;
        case 'candidate-pair':
          final isSelectedFlag = values['selected'] == true;
          final isNominated = values['nominated'] == true;
          final isSucceeded = values['state']?.toString() == 'succeeded';

          int priority = -1;
          if (transportSelectedPairId != null &&
              report.id == transportSelectedPairId) {
            priority = 3;
          } else if (isSelectedFlag) {
            priority = 2;
          } else if (isNominated && isSucceeded) {
            priority = 1;
          } else if (isNominated || isSucceeded) {
            priority = 0;
          }

          if (priority >= 0 && priority > bestPairPriority) {
            bestPairPriority = priority;
            bestPair = values;
          }
          break;
      }
    }

    final videoOutboundCodec = _buildCodec('video', outboundVideoValues, codecsById);
    final videoInboundCodec = _buildCodec('video', inboundVideoValues, codecsById);
    final audioOutboundCodec = _buildCodec('audio', outboundAudioValues, codecsById);
    final audioInboundCodec = _buildCodec('audio', inboundAudioValues, codecsById);

    final outboundVideo = outboundVideoValues != null
        ? _buildOutboundVideo(outboundVideoValues, outboundVideoTsRaw, nowMs)
        : _latest.outboundVideo;
    final inboundVideo = inboundVideoValues != null
        ? _buildInboundVideo(inboundVideoValues, inboundVideoTsRaw, nowMs)
        : _latest.inboundVideo;

    final remoteInboundVideo = remoteInboundVideoValues != null
        ? _buildRemoteInbound(remoteInboundVideoValues)
        : _latest.remoteInboundVideo;
    final remoteInboundAudio = remoteInboundAudioValues != null
        ? _buildRemoteInbound(remoteInboundAudioValues)
        : _latest.remoteInboundAudio;

    final selectedPair = bestPair != null
        ? _buildSelectedPair(
            bestPair,
            localCandidatesById,
            remoteCandidatesById,
          )
        : _latest.selectedPair;

    final rttMs = remoteInboundVideo?.rttMs ??
        remoteInboundAudio?.rttMs ??
        selectedPair?.currentRoundTripTimeMs;
    if (rttMs != null && rttMs >= 0) {
      _rttSumMs += rttMs;
      _rttSamples++;
    }
    final fractionLost =
        remoteInboundVideo?.fractionLost ?? remoteInboundAudio?.fractionLost;
    if (fractionLost != null && fractionLost >= 0) {
      _lossPctSum += fractionLost * 100.0;
      _lossSamples++;
    }
    final jitterMs =
        remoteInboundVideo?.jitterMs ?? remoteInboundAudio?.jitterMs;
    if (jitterMs != null && jitterMs >= 0) {
      _jitterSumMs += jitterMs;
      _jitterSamples++;
    }
    final freeze = inboundVideo?.freezeCount ?? 0;
    if (freeze > _maxFreezeCount) {
      _maxFreezeCount = freeze;
    }

    _latest = CallDiagnosticsSnapshot(
      videoOutboundCodec: videoOutboundCodec ?? _latest.videoOutboundCodec,
      videoInboundCodec: videoInboundCodec ?? _latest.videoInboundCodec,
      audioOutboundCodec: audioOutboundCodec ?? _latest.audioOutboundCodec,
      audioInboundCodec: audioInboundCodec ?? _latest.audioInboundCodec,
      outboundVideo: outboundVideo,
      inboundVideo: inboundVideo,
      remoteInboundVideo: remoteInboundVideo,
      remoteInboundAudio: remoteInboundAudio,
      selectedPair: selectedPair,
      turnSource: _turnSource,
      turnFetchOutcome: _turnFetchOutcome,
      turnFetchMs: _turnFetchMs,
      turnPrewarmJoined: _turnPrewarmJoined,
      relayOnly: _relayOnly,
      captureProfile: _captureProfile,
      degradationPreference: _degradationPreference,
      codecPreference: _codecPreference,
      localOpusFmtp: _localOpusFmtp,
      remoteOpusFmtp: _remoteOpusFmtp,
      currentLadderLevel: _currentLadderLevel,
      connectedElapsedSec: _connectedElapsedSec(),
      iceRestartCount: _iceRestartCount,
      lastIceRestartElapsedSec: _lastIceRestartElapsedSec(),
      dataSaverEnabled: _dataSaverEnabled,
      remoteQualityCapKbps: _remoteQualityCapKbps,
      remoteQualityRequestsSent: _remoteQualityRequestsSent,
      remoteQualityRequestsReceived: _remoteQualityRequestsReceived,
      transitions: List<CallLadderTransitionEvent>.unmodifiable(_transitions),
      totalLadderTransitions: _totalLadderTransitions,
      avgRttMs: _computedAvgRttMs,
      avgLossPctX10: _computedAvgLossPctX10,
      avgJitterMs: _computedAvgJitterMs,
      maxFreezeCount: _maxFreezeCount,
    );
    return _latest;
  }

  /// Menghasilkan ringkasan teks siap salin yang sudah melewati sanitasi akhir.
  String toSanitizedReportText() {
    final s = _latest;
    final connectedSec = _connectedElapsedSec();
    final lastRestartSec = _lastIceRestartElapsedSec();
    final buf = StringBuffer()
      ..writeln('=== Mekaar Call Diagnostics (Tahap 0, efemeral) ===')
      ..writeln('[Session]')
      ..writeln('captureProfile=${s.captureProfile}')
      ..writeln('turnSource=${s.turnSource}')
      ..writeln('turnFetchOutcome=${s.turnFetchOutcome}')
      ..writeln('turnFetchMs=${s.turnFetchMs ?? '-'}')
      ..writeln('turnPrewarmJoined=${s.turnPrewarmJoined}')
      ..writeln('relayOnly=${s.relayOnly}')
      ..writeln('degradationPreference=${s.degradationPreference ?? '-'}')
      ..writeln('connectedElapsedSec=${connectedSec ?? '-'}')
      ..writeln('currentLadderLevel=${s.currentLadderLevel}')
      ..writeln('dataSaverEnabled=${s.dataSaverEnabled}')
      ..writeln('remoteQualityCapKbps=${s.remoteQualityCapKbps ?? '-'}')
      ..writeln(
        'remoteQualityReqSent=${s.remoteQualityRequestsSent} received=${s.remoteQualityRequestsReceived}',
      )
      ..writeln('iceRestartCount=${s.iceRestartCount}')
      ..writeln('lastIceRestartElapsedSec=${lastRestartSec ?? '-'}')
      ..writeln('[Codecs]')
      ..writeln('codecPreference=${s.codecPreference ?? '-'}')
      ..writeln('videoOutbound=${_formatCodec(s.videoOutboundCodec)}')
      ..writeln('videoInbound=${_formatCodec(s.videoInboundCodec)}')
      ..writeln('audioOutbound=${_formatCodec(s.audioOutboundCodec)}')
      ..writeln('audioInbound=${_formatCodec(s.audioInboundCodec)}')
      ..writeln('localOpusFmtp=${s.localOpusFmtp ?? '-'}')
      ..writeln('remoteOpusFmtp=${s.remoteOpusFmtp ?? '-'}')
      ..writeln('[Outbound Video]')
      ..writeln('bitrateKbps=${_fmtDouble(s.outboundVideo?.bitrateKbps)}')
      ..writeln(
        'resolution=${_fmtRes(s.outboundVideo?.frameWidth, s.outboundVideo?.frameHeight)}',
      )
      ..writeln('fps=${_fmtDouble(s.outboundVideo?.framesPerSecond)}')
      ..writeln('framesEncoded=${s.outboundVideo?.framesEncoded ?? '-'}')
      ..writeln(
        'retransmittedPacketsSent=${s.outboundVideo?.retransmittedPacketsSent ?? '-'}',
      )
      ..writeln(
        'nack=${s.outboundVideo?.nackCount ?? '-'} pli=${s.outboundVideo?.pliCount ?? '-'} fir=${s.outboundVideo?.firCount ?? '-'}',
      )
      ..writeln(
        'qualityLimitationReason=${s.outboundVideo?.qualityLimitationReason ?? '-'}',
      )
      ..writeln(
        'encoderImplementation=${s.outboundVideo?.encoderImplementation ?? '-'}',
      )
      ..writeln('[Inbound Video]')
      ..writeln('bitrateKbps=${_fmtDouble(s.inboundVideo?.bitrateKbps)}')
      ..writeln(
        'resolution=${_fmtRes(s.inboundVideo?.frameWidth, s.inboundVideo?.frameHeight)}',
      )
      ..writeln('fps=${_fmtDouble(s.inboundVideo?.framesPerSecond)}')
      ..writeln('framesDecoded=${s.inboundVideo?.framesDecoded ?? '-'}')
      ..writeln('framesDropped=${s.inboundVideo?.framesDropped ?? '-'}')
      ..writeln('freezeCount=${s.inboundVideo?.freezeCount ?? '-'}')
      ..writeln(
        'totalFreezesDurationSec=${_fmtDouble(s.inboundVideo?.totalFreezesDurationSec)}',
      )
      ..writeln(
        'avgJitterBufferDelayMs=${_fmtDouble(s.inboundVideo?.avgJitterBufferDelayMs)}',
      )
      ..writeln(
        'nack=${s.inboundVideo?.nackCount ?? '-'} pli=${s.inboundVideo?.pliCount ?? '-'} fir=${s.inboundVideo?.firCount ?? '-'}',
      )
      ..writeln('keyFramesDecoded=${s.inboundVideo?.keyFramesDecoded ?? '-'}')
      ..writeln(
        'decoderImplementation=${s.inboundVideo?.decoderImplementation ?? '-'}',
      )
      ..writeln('[Remote Inbound]')
      ..writeln(
        'video: loss=${_fmtDouble(s.remoteInboundVideo?.fractionLost, digits: 3)} rttMs=${_fmtDouble(s.remoteInboundVideo?.rttMs)} jitterMs=${_fmtDouble(s.remoteInboundVideo?.jitterMs)}',
      )
      ..writeln(
        'audio: loss=${_fmtDouble(s.remoteInboundAudio?.fractionLost, digits: 3)} rttMs=${_fmtDouble(s.remoteInboundAudio?.rttMs)} jitterMs=${_fmtDouble(s.remoteInboundAudio?.jitterMs)}',
      )
      ..writeln('[Selected ICE Pair]')
      ..writeln('localType=${s.selectedPair?.localCandidateType ?? '-'}')
      ..writeln('remoteType=${s.selectedPair?.remoteCandidateType ?? '-'}')
      ..writeln('protocol=${s.selectedPair?.protocol ?? '-'}')
      ..writeln('relayProtocol=${s.selectedPair?.relayProtocol ?? '-'}')
      ..writeln('rttMs=${_fmtDouble(s.selectedPair?.currentRoundTripTimeMs)}')
      ..writeln(
        'availableOutgoingBitrateKbps=${_fmtDouble(s.selectedPair?.availableOutgoingBitrateKbps)}',
      )
      ..writeln(
        'availableIncomingBitrateKbps=${_fmtDouble(s.selectedPair?.availableIncomingBitrateKbps)}',
      )
      ..writeln('[Ladder & ICE Timeline]');

    if (_transitions.isEmpty) {
      buf.writeln('transitions=(none)');
    } else {
      for (final event in _transitions) {
        buf.writeln(
          't+${event.elapsedSec}s: L${event.fromLevel}->L${event.toLevel} (${event.reason})',
        );
      }
    }

    return sanitizeDiagnosticText(buf.toString().trimRight());
  }

  /// Lapisan sanitasi akhir agar output bebas IPv4/IPv6, `a=candidate`, `c=IN`,
  /// serta baris header/fingerprint SDP penuh.
  static String sanitizeDiagnosticText(String raw) {
    final redactedLines = <String>[];
    final ipv4Regex = RegExp(r'\b(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?\b');
    final ipv6Regex = RegExp(
      r'(?:[0-9a-fA-F]{1,4}:){2,7}[0-9a-fA-F]{0,4}|::[0-9a-fA-F:]+',
    );
    final urlHostRegex = RegExp(
      r'\b(?:stun|turn|turns|https?):(?://)?\S+',
      caseSensitive: false,
    );

    for (final line in raw.split('\n')) {
      final trimmed = line.trimLeft();
      if (trimmed.startsWith('a=candidate:') ||
          trimmed.startsWith('c=IN ') ||
          trimmed.startsWith('v=0') ||
          trimmed.startsWith('o=') ||
          trimmed.startsWith('a=fingerprint:') ||
          trimmed.startsWith('a=ice-ufrag:') ||
          trimmed.startsWith('a=ice-pwd:') ||
          trimmed.startsWith('a=msid:')) {
        continue;
      }
      var clean = line.replaceAll(urlHostRegex, '[redacted-url]');
      clean = clean.replaceAll(ipv4Regex, '[redacted-ip]');
      clean = clean.replaceAll(ipv6Regex, '[redacted-ip]');
      redactedLines.add(clean);
    }
    return redactedLines.join('\n');
  }

  void _rebuildMetadataSnapshot({bool clearSelectedPair = false}) {
    _latest = CallDiagnosticsSnapshot(
      videoOutboundCodec: _latest.videoOutboundCodec,
      videoInboundCodec: _latest.videoInboundCodec,
      audioOutboundCodec: _latest.audioOutboundCodec,
      audioInboundCodec: _latest.audioInboundCodec,
      outboundVideo: _latest.outboundVideo,
      inboundVideo: _latest.inboundVideo,
      remoteInboundVideo: _latest.remoteInboundVideo,
      remoteInboundAudio: _latest.remoteInboundAudio,
      selectedPair: clearSelectedPair ? null : _latest.selectedPair,
      turnSource: _turnSource,
      turnFetchOutcome: _turnFetchOutcome,
      turnFetchMs: _turnFetchMs,
      turnPrewarmJoined: _turnPrewarmJoined,
      relayOnly: _relayOnly,
      captureProfile: _captureProfile,
      degradationPreference: _degradationPreference,
      codecPreference: _codecPreference,
      localOpusFmtp: _localOpusFmtp,
      remoteOpusFmtp: _remoteOpusFmtp,
      currentLadderLevel: _currentLadderLevel,
      connectedElapsedSec: _connectedElapsedSec(),
      iceRestartCount: _iceRestartCount,
      lastIceRestartElapsedSec: _lastIceRestartElapsedSec(),
      dataSaverEnabled: _dataSaverEnabled,
      remoteQualityCapKbps: _remoteQualityCapKbps,
      remoteQualityRequestsSent: _remoteQualityRequestsSent,
      remoteQualityRequestsReceived: _remoteQualityRequestsReceived,
      transitions: List<CallLadderTransitionEvent>.unmodifiable(_transitions),
      totalLadderTransitions: _totalLadderTransitions,
      avgRttMs: _computedAvgRttMs,
      avgLossPctX10: _computedAvgLossPctX10,
      avgJitterMs: _computedAvgJitterMs,
      maxFreezeCount: _maxFreezeCount,
    );
  }

  CallCodecDiagnostics? _buildCodec(
    String kind,
    Map<dynamic, dynamic>? rtpValues,
    Map<String, Map<dynamic, dynamic>> codecsById,
  ) {
    if (rtpValues == null) return null;
    final codecId = rtpValues['codecId']?.toString();
    if (codecId == null || codecId.isEmpty) return null;
    final codec = codecsById[codecId];
    if (codec == null) return null;
    return CallCodecDiagnostics(
      kind: kind,
      mimeType: _safeString(codec['mimeType']),
      payloadType: _toNullableInt(codec['payloadType']),
      clockRate: _toNullableInt(codec['clockRate']),
      channels: _toNullableInt(codec['channels']),
      sdpFmtpLine: _safeString(codec['sdpFmtpLine']),
    );
  }

  CallOutboundVideoDiagnostics _buildOutboundVideo(
    Map<dynamic, dynamic> values,
    double rawTs,
    int fallbackMs,
  ) {
    final ssrc = _toNullableInt(values['ssrc']);
    final tsMs = _parseTimestampMs(rawTs) ?? fallbackMs;
    final bytesSent = _toNullableInt(values['bytesSent']);

    double? bitrateKbps;
    final ssrcChanged =
        ssrc != null &&
        _prevOutboundVideoSsrc != null &&
        ssrc != _prevOutboundVideoSsrc;
    if (bytesSent != null) {
      if (!ssrcChanged &&
          _prevOutboundVideoTsMs != null &&
          _prevOutboundBytesSent != null &&
          tsMs > _prevOutboundVideoTsMs! &&
          bytesSent >= _prevOutboundBytesSent!) {
        final elapsedMs = tsMs - _prevOutboundVideoTsMs!;
        bitrateKbps = ((bytesSent - _prevOutboundBytesSent!) * 8.0) / elapsedMs;
      }
      _prevOutboundVideoSsrc = ssrc;
      _prevOutboundVideoTsMs = tsMs;
      _prevOutboundBytesSent = bytesSent;
    }

    return CallOutboundVideoDiagnostics(
      bitrateKbps: bitrateKbps,
      frameWidth: _toNullableInt(values['frameWidth']),
      frameHeight: _toNullableInt(values['frameHeight']),
      framesPerSecond: _toNullableDouble(values['framesPerSecond']),
      framesEncoded: _toNullableInt(values['framesEncoded']),
      retransmittedPacketsSent: _toNullableInt(
        values['retransmittedPacketsSent'],
      ),
      nackCount: _toNullableInt(values['nackCount']),
      pliCount: _toNullableInt(values['pliCount']),
      firCount: _toNullableInt(values['firCount']),
      qualityLimitationReason: _safeString(values['qualityLimitationReason']),
      encoderImplementation: _safeString(values['encoderImplementation']),
    );
  }

  CallInboundVideoDiagnostics _buildInboundVideo(
    Map<dynamic, dynamic> values,
    double rawTs,
    int fallbackMs,
  ) {
    final ssrc = _toNullableInt(values['ssrc']);
    final tsMs = _parseTimestampMs(rawTs) ?? fallbackMs;
    final bytesReceived = _toNullableInt(values['bytesReceived']);
    final jbDelaySec = _toNullableDouble(values['jitterBufferDelay']);
    final jbEmitted = _toNullableInt(values['jitterBufferEmittedCount']);

    final ssrcChanged =
        ssrc != null &&
        _prevInboundVideoSsrc != null &&
        ssrc != _prevInboundVideoSsrc;

    double? bitrateKbps;
    if (bytesReceived != null) {
      if (!ssrcChanged &&
          _prevInboundVideoTsMs != null &&
          _prevInboundBytesReceived != null &&
          tsMs > _prevInboundVideoTsMs! &&
          bytesReceived >= _prevInboundBytesReceived!) {
        final elapsedMs = tsMs - _prevInboundVideoTsMs!;
        bitrateKbps =
            ((bytesReceived - _prevInboundBytesReceived!) * 8.0) / elapsedMs;
      }
      _prevInboundVideoTsMs = tsMs;
      _prevInboundBytesReceived = bytesReceived;
    }

    double? avgJbMs;
    if (jbDelaySec != null && jbEmitted != null && jbEmitted > 0) {
      if (!ssrcChanged &&
          _prevInboundJitterBufferDelaySec != null &&
          _prevInboundJitterBufferEmitted != null &&
          jbDelaySec >= _prevInboundJitterBufferDelaySec! &&
          jbEmitted > _prevInboundJitterBufferEmitted!) {
        final deltaDelay = jbDelaySec - _prevInboundJitterBufferDelaySec!;
        final deltaEmitted = jbEmitted - _prevInboundJitterBufferEmitted!;
        avgJbMs = (deltaDelay / deltaEmitted) * 1000.0;
      } else {
        avgJbMs = (jbDelaySec / jbEmitted) * 1000.0;
      }
      _prevInboundJitterBufferDelaySec = jbDelaySec;
      _prevInboundJitterBufferEmitted = jbEmitted;
    }

    if (ssrc != null) {
      _prevInboundVideoSsrc = ssrc;
    }

    return CallInboundVideoDiagnostics(
      bitrateKbps: bitrateKbps,
      frameWidth: _toNullableInt(values['frameWidth']),
      frameHeight: _toNullableInt(values['frameHeight']),
      framesPerSecond: _toNullableDouble(values['framesPerSecond']),
      framesDecoded: _toNullableInt(values['framesDecoded']),
      framesDropped: _toNullableInt(values['framesDropped']),
      freezeCount: _toNullableInt(values['freezeCount']),
      totalFreezesDurationSec: _toNullableDouble(values['totalFreezesDuration']),
      avgJitterBufferDelayMs: avgJbMs,
      nackCount: _toNullableInt(values['nackCount']),
      pliCount: _toNullableInt(values['pliCount']),
      firCount: _toNullableInt(values['firCount']),
      keyFramesDecoded: _toNullableInt(values['keyFramesDecoded']),
      decoderImplementation: _safeString(values['decoderImplementation']),
    );
  }

  CallRemoteInboundDiagnostics _buildRemoteInbound(
    Map<dynamic, dynamic> values,
  ) {
    final rawRtt = _toNullableDouble(values['roundTripTime']);
    final rawJitter = _toNullableDouble(values['jitter']);
    return CallRemoteInboundDiagnostics(
      fractionLost: _toNullableDouble(values['fractionLost']),
      rttMs: rawRtt != null ? _toMillis(rawRtt) : null,
      jitterMs: rawJitter != null ? _toMillis(rawJitter) : null,
    );
  }

  CallSelectedPairDiagnostics _buildSelectedPair(
    Map<dynamic, dynamic> pairValues,
    Map<String, Map<dynamic, dynamic>> localCandidatesById,
    Map<String, Map<dynamic, dynamic>> remoteCandidatesById,
  ) {
    final localId = pairValues['localCandidateId']?.toString();
    final remoteId = pairValues['remoteCandidateId']?.toString();
    final localCand = localId != null ? localCandidatesById[localId] : null;
    final remoteCand = remoteId != null ? remoteCandidatesById[remoteId] : null;

    final rawRtt = _toNullableDouble(pairValues['currentRoundTripTime']);
    final outBps = _toNullableDouble(pairValues['availableOutgoingBitrate']);
    final inBps = _toNullableDouble(pairValues['availableIncomingBitrate']);

    return CallSelectedPairDiagnostics(
      localCandidateType: _safeString(localCand?['candidateType']),
      remoteCandidateType: _safeString(remoteCand?['candidateType']),
      protocol: _safeString(localCand?['protocol'] ?? pairValues['protocol']),
      relayProtocol: _safeString(localCand?['relayProtocol']),
      currentRoundTripTimeMs: rawRtt != null ? _toMillis(rawRtt) : null,
      availableOutgoingBitrateKbps: outBps != null ? outBps / 1000.0 : null,
      availableIncomingBitrateKbps: inBps != null ? inBps / 1000.0 : null,
    );
  }

  int? _connectedElapsedSec() {
    final connected = _connectedAt;
    if (connected == null) return null;
    return _clock().difference(connected).inSeconds.clamp(0, 1 << 30);
  }

  int? _lastIceRestartElapsedSec() {
    final last = _lastIceRestartAt;
    if (last == null) return null;
    return _clock().difference(last).inSeconds.clamp(0, 1 << 30);
  }

  int _elapsedFromAnchorSec() {
    final anchor = _connectedAt ?? _sessionStartedAt;
    if (anchor == null) return 0;
    return _clock().difference(anchor).inSeconds.clamp(0, 1 << 30);
  }

  static String _formatCodec(CallCodecDiagnostics? c) {
    if (c == null) return '-';
    final parts = <String>[
      c.mimeType ?? 'unknown',
      if (c.payloadType != null) 'pt=${c.payloadType}',
      if (c.clockRate != null) '${c.clockRate}Hz',
      if (c.channels != null) '${c.channels}ch',
      if (c.sdpFmtpLine != null && c.sdpFmtpLine!.isNotEmpty)
        'fmtp=${c.sdpFmtpLine}',
    ];
    return parts.join(' ');
  }

  static String _fmtRes(int? w, int? h) => (w != null && h != null) ? '${w}x$h' : '-';

  static String _fmtDouble(double? v, {int digits = 1}) =>
      v != null ? v.toStringAsFixed(digits) : '-';

  static String? _safeString(dynamic v) {
    if (v == null) return null;
    final s = v.toString().trim();
    return s.isEmpty ? null : s;
  }

  static double _toMillis(double raw) => raw <= 10.0 ? raw * 1000.0 : raw;

  static int? _parseTimestampMs(double raw) {
    if (raw <= 0) return null;
    if (raw > 1e14) return (raw / 1000).round();
    if (raw < 1e11) return (raw * 1000).round();
    return raw.round();
  }

  static int? _toNullableInt(dynamic v) {
    if (v == null) return null;
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v.toString());
  }

  static double? _toNullableDouble(dynamic v) {
    if (v == null) return null;
    if (v is double) return v;
    if (v is num) return v.toDouble();
    return double.tryParse(v.toString());
  }
}
