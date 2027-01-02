import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../data/models/message_model.dart';
import '../utils/error_resolver.dart';

/// Kategori diagnostik resmi Tahap 1 (dikunci: hanya panggilan & chat).
enum DiagnosticCategory { call, chat }

/// Kelas perangkat kasar (3B-Penuh: tanpa model/brand/SoC mentah).
@immutable
class DiagnosticDeviceTier {
  final String appVersion;
  final String platform;
  final String osBucket;
  final String ramBucket;
  final String cpuCoresBucket;

  const DiagnosticDeviceTier({
    this.appVersion = '0.0.0',
    this.platform = 'other',
    this.osBucket = 'unknown',
    this.ramBucket = 'unknown',
    this.cpuCoresBucket = 'unknown',
  });

  static String bucketRamBytes(int? bytes) {
    if (bytes == null || bytes <= 0) return 'unknown';
    final gb = bytes / (1024 * 1024 * 1024);
    if (gb <= 4.5) return 'lte_4gb';
    if (gb <= 9.0) return '6_8gb';
    return 'gte_12gb';
  }

  static String bucketCpuCores(int? cores) {
    if (cores == null || cores <= 0) return 'unknown';
    if (cores <= 4) return 'lte_4';
    if (cores <= 8) return '6_8';
    return 'gt_8';
  }

  static String bucketAndroidSdk(int? sdkInt) {
    if (sdkInt == null || sdkInt <= 0) return 'unknown';
    if (sdkInt <= 30) return 'lte_11';
    if (sdkInt <= 33) return '12_13';
    return '14_plus';
  }

  static String bucketIosMajor(int? major) {
    if (major == null || major <= 0) return 'unknown';
    if (major <= 16) return 'ios_lte_16';
    return 'ios_17_plus';
  }

  static String bucketDurationSec(int seconds) {
    if (seconds <= 0) return 'none';
    if (seconds < 15) return 'lt_15s';
    if (seconds < 60) return '15_60s';
    if (seconds < 300) return '1_5m';
    if (seconds < 900) return '5_15m';
    return 'gt_15m';
  }

  static String bucketRoomCount(int? count) {
    if (count == null || count < 0) return 'unknown';
    if (count == 0) return '0';
    if (count <= 5) return '1_5';
    if (count <= 20) return '6_20';
    return 'gt_20';
  }

  static String bucketDecryptJobs(int? count) {
    if (count == null || count < 0) return 'excluded';
    if (count == 0) return '0';
    if (count <= 5) return '1_5';
    if (count <= 20) return '6_20';
    return 'gt_20';
  }
}

/// Builder payload allowlist tunggal — dipakai bersama untuk RPC server DAN contoh UI.
class DiagnosticsPayloadBuilder {
  DiagnosticsPayloadBuilder._();

  static const Set<String> callAllowlist = {
    'app_version',
    'platform',
    'os_bucket',
    'ram_bucket',
    'cpu_cores_bucket',
    'network_class',
    'call_kind',
    'connected',
    'failure_stage',
    'duration_bucket',
    'video_codec',
    'audio_codec',
    'selected_candidate_type',
    'selected_protocol',
    'turn_fetch_result',
    'end_ladder_level',
    'ladder_transitions',
    'ice_restart_count',
    'data_saver_enabled',
    'receiver_quality_requests',
    'freeze_count',
    'avg_rtt_ms',
    'loss_pct_x10',
    'avg_jitter_ms',
    'quality_limitation_reason',
  };

  static const Set<String> chatAllowlist = {
    'app_version',
    'platform',
    'os_bucket',
    'ram_bucket',
    'cpu_cores_bucket',
    'primary_network_class',
    'scope',
    'encryption_version',
    'send_attempts',
    'send_ok',
    'send_fail_encrypt',
    'send_fail_upload',
    'send_fail_insert',
    'send_fail_network',
    'send_fail_auth',
    'send_fail_permission',
    'send_fail_unknown',
    'send_type_text',
    'send_type_image',
    'send_type_voice',
    'send_type_video',
    'send_type_file',
    'send_lat_lt250ms',
    'send_lat_250_1000ms',
    'send_lat_1_3s',
    'send_lat_gt3s',
    'decrypt_attempts',
    'decrypt_ok',
    'decrypt_fail_transient',
    'decrypt_fail_permanent',
    'inbox_loads',
    'inbox_fail',
    'inbox_tot_lt250ms',
    'inbox_tot_250_1000ms',
    'inbox_tot_1_3s',
    'inbox_tot_gt3s',
    'inbox_room_bucket',
    'inbox_decrypt_jobs_bucket',
    'rt_app_error',
    'rt_app_timeout',
    'rt_app_closed',
    'rt_app_reconnect',
    'rt_room_error',
    'rt_room_timeout',
    'rt_room_closed',
    'rt_room_reconnect',
    'media_up_ok',
    'media_up_fail',
    'media_down_ok',
    'media_down_fail',
    'media_size_lt1mb',
    'media_size_1_5mb',
    'media_size_5_20mb',
    'media_size_gt20mb',
    'media_dur_lt1s',
    'media_dur_1_5s',
    'media_dur_5_15s',
    'media_dur_gt15s',
  };

  static String _allowEnum(String? raw, Set<String> allowed, String fallback) {
    final normalized = raw?.trim().toLowerCase() ?? '';
    return allowed.contains(normalized) ? normalized : fallback;
  }

  static Map<String, dynamic> _filterAllowlist(
    Map<String, dynamic> raw,
    Set<String> allowlist,
  ) {
    final out = <String, dynamic>{};
    for (final entry in raw.entries) {
      if (allowlist.contains(entry.key)) {
        out[entry.key] = entry.value;
      }
    }
    return out;
  }

  static Map<String, dynamic> buildCallPayload({
    required DiagnosticDeviceTier tier,
    required String callKind,
    required bool connected,
    String networkClass = 'unknown',
    String failureStage = 'none',
    String durationBucket = 'none',
    String videoCodec = 'none',
    String audioCodec = 'none',
    String selectedCandidateType = 'unknown',
    String selectedProtocol = 'unknown',
    String turnFetchResult = 'not_used',
    int endLadderLevel = 0,
    int ladderTransitions = 0,
    int iceRestartCount = 0,
    bool dataSaverEnabled = false,
    int receiverQualityRequests = 0,
    int freezeCount = 0,
    int avgRttMs = 0,
    int lossPctX10 = 0,
    int avgJitterMs = 0,
    String qualityLimitationReason = 'none',
    Map<String, dynamic>? extraIgnoredFields,
  }) {
    final raw = <String, dynamic>{
      ...?extraIgnoredFields,
      'app_version': tier.appVersion,
      'platform': _allowEnum(tier.platform, const {'android', 'ios', 'other'}, 'other'),
      'os_bucket': _allowEnum(
        tier.osBucket,
        const {'lte_11', '12_13', '14_plus', 'ios_lte_16', 'ios_17_plus', 'unknown'},
        'unknown',
      ),
      'ram_bucket': _allowEnum(
        tier.ramBucket,
        const {'lte_4gb', '6_8gb', 'gte_12gb', 'unknown'},
        'unknown',
      ),
      'cpu_cores_bucket': _allowEnum(
        tier.cpuCoresBucket,
        const {'lte_4', '6_8', 'gt_8', 'unknown'},
        'unknown',
      ),
      'network_class': _allowEnum(
        networkClass,
        const {'wifi', 'cellular', 'other', 'unknown'},
        'unknown',
      ),
      'call_kind': _allowEnum(callKind, const {'voice', 'video'}, 'voice'),
      'connected': connected,
      'failure_stage': _allowEnum(
        failureStage,
        const {'none', 'permission', 'turn_fetch', 'signaling', 'ice', 'peer_timeout', 'other'},
        'none',
      ),
      'duration_bucket': _allowEnum(
        durationBucket,
        const {'none', 'lt_15s', '15_60s', '1_5m', '5_15m', 'gt_15m'},
        'none',
      ),
      'video_codec': _allowEnum(
        videoCodec,
        const {'none', 'vp8', 'vp9', 'h264', 'av1', 'other'},
        'none',
      ),
      'audio_codec': _allowEnum(
        audioCodec,
        const {'none', 'opus', 'other'},
        'none',
      ),
      'selected_candidate_type': _allowEnum(
        selectedCandidateType,
        const {'host', 'srflx', 'prflx', 'relay', 'unknown'},
        'unknown',
      ),
      'selected_protocol': _allowEnum(
        selectedProtocol,
        const {'udp', 'tcp', 'tls', 'unknown'},
        'unknown',
      ),
      'turn_fetch_result': _allowEnum(
        turnFetchResult,
        const {'not_used', 'ok_cache', 'ok_network', 'fallback', 'failed'},
        'not_used',
      ),
      'end_ladder_level': endLadderLevel.clamp(0, 10),
      'ladder_transitions': ladderTransitions.clamp(0, 1000),
      'ice_restart_count': iceRestartCount.clamp(0, 50),
      'data_saver_enabled': dataSaverEnabled,
      'receiver_quality_requests': receiverQualityRequests.clamp(0, 200),
      'freeze_count': freezeCount.clamp(0, 1000),
      'avg_rtt_ms': avgRttMs.clamp(0, 60000),
      'loss_pct_x10': lossPctX10.clamp(0, 1000),
      'avg_jitter_ms': avgJitterMs.clamp(0, 10000),
      'quality_limitation_reason': _allowEnum(
        qualityLimitationReason,
        const {'none', 'bandwidth', 'cpu', 'other'},
        'none',
      ),
    };
    return _filterAllowlist(raw, callAllowlist);
  }

  static Map<String, dynamic> buildChatPayload({
    required DiagnosticDeviceTier tier,
    required Map<String, dynamic> counters,
  }) {
    final merged = <String, dynamic>{
      'app_version': tier.appVersion,
      'platform': _allowEnum(tier.platform, const {'android', 'ios', 'other'}, 'other'),
      'os_bucket': _allowEnum(
        tier.osBucket,
        const {'lte_11', '12_13', '14_plus', 'ios_lte_16', 'ios_17_plus', 'unknown'},
        'unknown',
      ),
      'ram_bucket': _allowEnum(
        tier.ramBucket,
        const {'lte_4gb', '6_8gb', 'gte_12gb', 'unknown'},
        'unknown',
      ),
      'cpu_cores_bucket': _allowEnum(
        tier.cpuCoresBucket,
        const {'lte_4', '6_8', 'gt_8', 'unknown'},
        'unknown',
      ),
      ...counters,
    };
    return _filterAllowlist(merged, chatAllowlist);
  }

  static Map<String, dynamic> buildSampleCallPayload() {
    return buildCallPayload(
      tier: const DiagnosticDeviceTier(
        appVersion: '2.16.11',
        platform: 'android',
        osBucket: '14_plus',
        ramBucket: '6_8gb',
        cpuCoresBucket: '6_8',
      ),
      callKind: 'video',
      connected: true,
      networkClass: 'wifi',
      durationBucket: '1_5m',
      videoCodec: 'vp8',
      audioCodec: 'opus',
      selectedCandidateType: 'relay',
      selectedProtocol: 'udp',
      turnFetchResult: 'ok_cache',
      endLadderLevel: 4,
      ladderTransitions: 2,
      iceRestartCount: 0,
      dataSaverEnabled: false,
      avgRttMs: 68,
      lossPctX10: 5,
      avgJitterMs: 12,
    );
  }

  static Map<String, dynamic> buildSampleChatPayload() {
    return buildChatPayload(
      tier: const DiagnosticDeviceTier(
        appVersion: '2.16.11',
        platform: 'android',
        osBucket: '14_plus',
        ramBucket: '6_8gb',
        cpuCoresBucket: '6_8',
      ),
      counters: const {
        'primary_network_class': 'wifi',
        'scope': 'mixed',
        'encryption_version': 2,
        'send_attempts': 12,
        'send_ok': 12,
        'send_type_text': 10,
        'send_type_image': 2,
        'send_lat_lt250ms': 9,
        'send_lat_250_1000ms': 3,
        'decrypt_attempts': 15,
        'decrypt_ok': 15,
        'inbox_loads': 3,
        'inbox_tot_lt250ms': 2,
        'inbox_tot_250_1000ms': 1,
        'inbox_room_bucket': '1_5',
        'inbox_decrypt_jobs_bucket': '1_5',
        'media_up_ok': 2,
        'media_size_lt1mb': 2,
        'media_dur_lt1s': 2,
      },
    );
  }
}

/// Kolektor agregat chat murni di memori (tidak pernah per pesan, nol disk).
class ChatDiagnosticsCollector {
  bool _canCount = false;
  bool _hasPrivate = false;
  bool _hasGroup = false;
  int _lastEncryptionVersion = 0;
  String _networkClass = 'unknown';

  int _sendAttempts = 0;
  int _sendOk = 0;
  int _sendFailEncrypt = 0;
  int _sendFailUpload = 0;
  int _sendFailInsert = 0;
  int _sendFailNetwork = 0;
  int _sendFailAuth = 0;
  int _sendFailPermission = 0;
  int _sendFailUnknown = 0;
  int _sendTypeText = 0;
  int _sendTypeImage = 0;
  int _sendTypeVoice = 0;
  int _sendTypeVideo = 0;
  int _sendTypeFile = 0;
  int _sendLatLt250 = 0;
  int _sendLat250_1000 = 0;
  int _sendLat1_3s = 0;
  int _sendLatGt3s = 0;

  int _decryptAttempts = 0;
  int _decryptOk = 0;
  int _decryptFailTransient = 0;
  int _decryptFailPermanent = 0;

  int _inboxLoads = 0;
  int _inboxFail = 0;
  int _inboxTotLt250 = 0;
  int _inboxTot250_1000 = 0;
  int _inboxTot1_3s = 0;
  int _inboxTotGt3s = 0;
  String _inboxRoomBucket = 'unknown';
  String _inboxDecryptJobsBucket = 'excluded';

  int _rtAppError = 0;
  int _rtAppTimeout = 0;
  int _rtAppClosed = 0;
  int _rtAppReconnect = 0;
  int _rtRoomError = 0;
  int _rtRoomTimeout = 0;
  int _rtRoomClosed = 0;
  int _rtRoomReconnect = 0;

  int _mediaUpOk = 0;
  int _mediaUpFail = 0;
  int _mediaDownOk = 0;
  int _mediaDownFail = 0;
  int _mediaSizeLt1mb = 0;
  int _mediaSize1_5mb = 0;
  int _mediaSize5_20mb = 0;
  int _mediaSizeGt20mb = 0;
  int _mediaDurLt1s = 0;
  int _mediaDur1_5s = 0;
  int _mediaDur5_15s = 0;
  int _mediaDurGt15s = 0;

  void setCountingEnabled(bool enabled) {
    if (!enabled) {
      discard();
    }
    _canCount = enabled;
  }

  void setNetworkClass(String networkClass) {
    if (!_canCount) return;
    _networkClass = networkClass;
  }

  bool get hasActivity =>
      _sendAttempts > 0 ||
      _decryptAttempts > 0 ||
      _inboxLoads > 0 ||
      _rtAppError > 0 ||
      _rtAppTimeout > 0 ||
      _rtAppClosed > 0 ||
      _rtAppReconnect > 0 ||
      _rtRoomError > 0 ||
      _rtRoomTimeout > 0 ||
      _rtRoomClosed > 0 ||
      _rtRoomReconnect > 0 ||
      _mediaUpOk > 0 ||
      _mediaUpFail > 0 ||
      _mediaDownOk > 0 ||
      _mediaDownFail > 0;

  void recordSend({
    required bool isGroup,
    required int encryptionVersion,
    required MessageType type,
    required bool success,
    required bool isExcludedRoom,
    bool isViewOnce = false,
    bool isControlEvent = false,
    String failStage = 'unknown',
    int latencyMs = 0,
  }) {
    if (!_canCount || isExcludedRoom || isViewOnce || isControlEvent) return;
    if (type == MessageType.system || type == MessageType.location) return;

    if (isGroup) {
      _hasGroup = true;
    } else {
      _hasPrivate = true;
    }
    _lastEncryptionVersion = const {0, 1, 2}.contains(encryptionVersion)
        ? encryptionVersion
        : 9;

    _sendAttempts++;
    if (success) {
      _sendOk++;
    } else {
      switch (failStage) {
        case 'encrypt':
          _sendFailEncrypt++;
        case 'upload':
          _sendFailUpload++;
        case 'insert':
          _sendFailInsert++;
        case 'network':
          _sendFailNetwork++;
        case 'auth':
          _sendFailAuth++;
        case 'permission':
          _sendFailPermission++;
        default:
          _sendFailUnknown++;
      }
    }

    switch (type) {
      case MessageType.text:
        _sendTypeText++;
      case MessageType.image:
        _sendTypeImage++;
      case MessageType.voice:
        _sendTypeVoice++;
      case MessageType.video:
        _sendTypeVideo++;
      case MessageType.file:
        _sendTypeFile++;
      case MessageType.system:
      case MessageType.location:
        break;
    }

    if (latencyMs < 250) {
      _sendLatLt250++;
    } else if (latencyMs < 1000) {
      _sendLat250_1000++;
    } else if (latencyMs < 3000) {
      _sendLat1_3s++;
    } else {
      _sendLatGt3s++;
    }
  }

  void recordDecrypt({
    required bool isGroup,
    required int encryptionVersion,
    required bool success,
    required bool isExcludedRoom,
    bool isPermanentFailure = false,
  }) {
    if (!_canCount || isExcludedRoom) return;
    if (isGroup) {
      _hasGroup = true;
    } else {
      _hasPrivate = true;
    }
    _lastEncryptionVersion = const {0, 1, 2}.contains(encryptionVersion)
        ? encryptionVersion
        : 9;
    _decryptAttempts++;
    if (success) {
      _decryptOk++;
    } else if (isPermanentFailure) {
      _decryptFailPermanent++;
    } else {
      _decryptFailTransient++;
    }
  }

  void recordInboxTiming({
    required bool success,
    required int totalMs,
    required int visibleRoomCount,
    int? nonVaultDecryptJobs,
  }) {
    if (!_canCount) return;
    _inboxLoads++;
    if (!success) {
      _inboxFail++;
    }
    if (totalMs < 250) {
      _inboxTotLt250++;
    } else if (totalMs < 1000) {
      _inboxTot250_1000++;
    } else if (totalMs < 3000) {
      _inboxTot1_3s++;
    } else {
      _inboxTotGt3s++;
    }
    _inboxRoomBucket = DiagnosticDeviceTier.bucketRoomCount(visibleRoomCount);
    _inboxDecryptJobsBucket = DiagnosticDeviceTier.bucketDecryptJobs(
      nonVaultDecryptJobs,
    );
  }

  void recordRealtimeEvent({
    required String channelType,
    required String event,
  }) {
    if (!_canCount) return;
    final isApp = channelType == 'app';
    switch (event) {
      case 'error':
        isApp ? _rtAppError++ : _rtRoomError++;
      case 'timeout':
        isApp ? _rtAppTimeout++ : _rtRoomTimeout++;
      case 'closed':
        isApp ? _rtAppClosed++ : _rtRoomClosed++;
      case 'reconnect':
        isApp ? _rtAppReconnect++ : _rtRoomReconnect++;
    }
  }

  void recordMediaTransfer({
    required bool isUpload,
    required bool success,
    required int byteSize,
    required int durationMs,
    required bool isExcludedRoom,
  }) {
    if (!_canCount || isExcludedRoom) return;
    if (isUpload) {
      success ? _mediaUpOk++ : _mediaUpFail++;
    } else {
      success ? _mediaDownOk++ : _mediaDownFail++;
    }
    final mb = byteSize / (1024 * 1024);
    if (mb < 1) {
      _mediaSizeLt1mb++;
    } else if (mb < 5) {
      _mediaSize1_5mb++;
    } else if (mb < 20) {
      _mediaSize5_20mb++;
    } else {
      _mediaSizeGt20mb++;
    }
    if (durationMs < 1000) {
      _mediaDurLt1s++;
    } else if (durationMs < 5000) {
      _mediaDur1_5s++;
    } else if (durationMs < 15000) {
      _mediaDur5_15s++;
    } else {
      _mediaDurGt15s++;
    }
  }

  Map<String, dynamic>? takeRawCountersAndReset() {
    if (!_canCount || !hasActivity) {
      discard();
      return null;
    }

    final scope = (_hasPrivate && _hasGroup)
        ? 'mixed'
        : (_hasGroup ? 'group' : 'private');
    final counters = <String, dynamic>{
      'primary_network_class': _networkClass,
      'scope': scope,
      'encryption_version': _lastEncryptionVersion,
      'send_attempts': _sendAttempts.clamp(0, 5000),
      'send_ok': _sendOk.clamp(0, 5000),
      'send_fail_encrypt': _sendFailEncrypt.clamp(0, 5000),
      'send_fail_upload': _sendFailUpload.clamp(0, 5000),
      'send_fail_insert': _sendFailInsert.clamp(0, 5000),
      'send_fail_network': _sendFailNetwork.clamp(0, 5000),
      'send_fail_auth': _sendFailAuth.clamp(0, 5000),
      'send_fail_permission': _sendFailPermission.clamp(0, 5000),
      'send_fail_unknown': _sendFailUnknown.clamp(0, 5000),
      'send_type_text': _sendTypeText.clamp(0, 5000),
      'send_type_image': _sendTypeImage.clamp(0, 5000),
      'send_type_voice': _sendTypeVoice.clamp(0, 5000),
      'send_type_video': _sendTypeVideo.clamp(0, 5000),
      'send_type_file': _sendTypeFile.clamp(0, 5000),
      'send_lat_lt250ms': _sendLatLt250.clamp(0, 5000),
      'send_lat_250_1000ms': _sendLat250_1000.clamp(0, 5000),
      'send_lat_1_3s': _sendLat1_3s.clamp(0, 5000),
      'send_lat_gt3s': _sendLatGt3s.clamp(0, 5000),
      'decrypt_attempts': _decryptAttempts.clamp(0, 10000),
      'decrypt_ok': _decryptOk.clamp(0, 10000),
      'decrypt_fail_transient': _decryptFailTransient.clamp(0, 10000),
      'decrypt_fail_permanent': _decryptFailPermanent.clamp(0, 10000),
      'inbox_loads': _inboxLoads.clamp(0, 1000),
      'inbox_fail': _inboxFail.clamp(0, 1000),
      'inbox_tot_lt250ms': _inboxTotLt250.clamp(0, 1000),
      'inbox_tot_250_1000ms': _inboxTot250_1000.clamp(0, 1000),
      'inbox_tot_1_3s': _inboxTot1_3s.clamp(0, 1000),
      'inbox_tot_gt3s': _inboxTotGt3s.clamp(0, 1000),
      'inbox_room_bucket': _inboxRoomBucket,
      'inbox_decrypt_jobs_bucket': _inboxDecryptJobsBucket,
      'rt_app_error': _rtAppError.clamp(0, 500),
      'rt_app_timeout': _rtAppTimeout.clamp(0, 500),
      'rt_app_closed': _rtAppClosed.clamp(0, 500),
      'rt_app_reconnect': _rtAppReconnect.clamp(0, 500),
      'rt_room_error': _rtRoomError.clamp(0, 500),
      'rt_room_timeout': _rtRoomTimeout.clamp(0, 500),
      'rt_room_closed': _rtRoomClosed.clamp(0, 500),
      'rt_room_reconnect': _rtRoomReconnect.clamp(0, 500),
      'media_up_ok': _mediaUpOk.clamp(0, 1000),
      'media_up_fail': _mediaUpFail.clamp(0, 1000),
      'media_down_ok': _mediaDownOk.clamp(0, 1000),
      'media_down_fail': _mediaDownFail.clamp(0, 1000),
      'media_size_lt1mb': _mediaSizeLt1mb.clamp(0, 1000),
      'media_size_1_5mb': _mediaSize1_5mb.clamp(0, 1000),
      'media_size_5_20mb': _mediaSize5_20mb.clamp(0, 1000),
      'media_size_gt20mb': _mediaSizeGt20mb.clamp(0, 1000),
      'media_dur_lt1s': _mediaDurLt1s.clamp(0, 1000),
      'media_dur_1_5s': _mediaDur1_5s.clamp(0, 1000),
      'media_dur_5_15s': _mediaDur5_15s.clamp(0, 1000),
      'media_dur_gt15s': _mediaDurGt15s.clamp(0, 1000),
    };

    discard();
    return counters;
  }

  Map<String, dynamic>? takeAndResetSnapshot(DiagnosticDeviceTier tier) {
    final counters = takeRawCountersAndReset();
    if (counters == null) return null;
    return DiagnosticsPayloadBuilder.buildChatPayload(
      tier: tier,
      counters: counters,
    );
  }

  void discard() {
    _hasPrivate = false;
    _hasGroup = false;
    _lastEncryptionVersion = 0;
    _networkClass = 'unknown';
    _sendAttempts = 0;
    _sendOk = 0;
    _sendFailEncrypt = 0;
    _sendFailUpload = 0;
    _sendFailInsert = 0;
    _sendFailNetwork = 0;
    _sendFailAuth = 0;
    _sendFailPermission = 0;
    _sendFailUnknown = 0;
    _sendTypeText = 0;
    _sendTypeImage = 0;
    _sendTypeVoice = 0;
    _sendTypeVideo = 0;
    _sendTypeFile = 0;
    _sendLatLt250 = 0;
    _sendLat250_1000 = 0;
    _sendLat1_3s = 0;
    _sendLatGt3s = 0;
    _decryptAttempts = 0;
    _decryptOk = 0;
    _decryptFailTransient = 0;
    _decryptFailPermanent = 0;
    _inboxLoads = 0;
    _inboxFail = 0;
    _inboxTotLt250 = 0;
    _inboxTot250_1000 = 0;
    _inboxTot1_3s = 0;
    _inboxTotGt3s = 0;
    _inboxRoomBucket = 'unknown';
    _inboxDecryptJobsBucket = 'excluded';
    _rtAppError = 0;
    _rtAppTimeout = 0;
    _rtAppClosed = 0;
    _rtAppReconnect = 0;
    _rtRoomError = 0;
    _rtRoomTimeout = 0;
    _rtRoomClosed = 0;
    _rtRoomReconnect = 0;
    _mediaUpOk = 0;
    _mediaUpFail = 0;
    _mediaDownOk = 0;
    _mediaDownFail = 0;
    _mediaSizeLt1mb = 0;
    _mediaSize1_5mb = 0;
    _mediaSize5_20mb = 0;
    _mediaSizeGt20mb = 0;
    _mediaDurLt1s = 0;
    _mediaDur1_5s = 0;
    _mediaDur5_15s = 0;
    _mediaDurGt15s = 0;
  }
}

/// Orkestrator tunggal log diagnostik opt-in (fire-and-forget, tanpa antrean disk).
class OptInDiagnosticsService {
  OptInDiagnosticsService._();

  static final OptInDiagnosticsService instance = OptInDiagnosticsService._();
  static const MethodChannel _securityChannel =
      MethodChannel('com.mekaar.mekaar_chat/security');

  bool _optInEnabled = false;
  bool _isAuthenticated = false;
  bool _isPinUnlocked = false;
  bool _isDecoy = false;
  bool _isGuest = false;
  bool _vaultScopeKnown = false;
  Set<String> _vaultedRoomIds = const {};
  Set<String> _vaultedUserIds = const {};
  Set<String> _guardianRoomIds = const {};
  DiagnosticDeviceTier? _cachedTier;

  final ChatDiagnosticsCollector chatCollector = ChatDiagnosticsCollector();

  @visibleForTesting
  Future<void> Function(String rpcName, Map<String, dynamic> payload)?
      rpcOverride;

  bool get optInEnabled => _optInEnabled;
  bool get isVaultScopeKnown => _vaultScopeKnown;

  /// Hanya boleh mengumpulkan/mengirim pada sesi Master PIN aktif terbuka.
  bool get canCollect =>
      _optInEnabled && _isAuthenticated && _isPinUnlocked && !_isDecoy && !_isGuest;

  void setOptIn(bool enabled) {
    _optInEnabled = enabled;
    chatCollector.setCountingEnabled(canCollect);
    if (canCollect) {
      unawaited(resolveDeviceTier());
    }
  }

  void updateSessionGate({
    required bool isAuthenticated,
    required bool isPinUnlocked,
    required bool isDecoy,
    required bool isGuest,
  }) {
    _isAuthenticated = isAuthenticated;
    _isPinUnlocked = isPinUnlocked;
    _isDecoy = isDecoy;
    _isGuest = isGuest;
    if (!isAuthenticated) {
      resetExcludedScope();
    }
    chatCollector.setCountingEnabled(canCollect);
    if (canCollect) {
      unawaited(resolveDeviceTier());
    }
  }

  void updateExcludedScope({
    required bool vaultScopeKnown,
    required Set<String> vaultedRoomIds,
    required Set<String> vaultedUserIds,
    Set<String> guardianRoomIds = const {},
  }) {
    _vaultScopeKnown = vaultScopeKnown;
    _vaultedRoomIds = Set<String>.unmodifiable(vaultedRoomIds);
    _vaultedUserIds = Set<String>.unmodifiable(vaultedUserIds);
    _guardianRoomIds = Set<String>.unmodifiable(guardianRoomIds);
  }

  void resetExcludedScope() {
    _vaultScopeKnown = false;
    _vaultedRoomIds = const {};
    _vaultedUserIds = const {};
    _guardianRoomIds = const {};
  }

  /// Fail-closed: mengembalikan `true` jika room tidak boleh dihitung.
  bool isRoomExcluded(
    String? roomId, {
    String? peerUserId,
    bool isGroup = false,
    bool isGuardianRoom = false,
  }) {
    if (!canCollect) return true;
    if (!_vaultScopeKnown) return true;
    if (isGuardianRoom) return true;
    if (roomId == null || roomId.trim().isEmpty) return true;
    final trimmedRoom = roomId.trim();
    if (_vaultedRoomIds.contains(trimmedRoom) ||
        _guardianRoomIds.contains(trimmedRoom)) {
      return true;
    }
    if (!isGroup &&
        peerUserId != null &&
        peerUserId.trim().isNotEmpty &&
        _vaultedUserIds.contains(peerUserId.trim())) {
      return true;
    }
    return false;
  }

  static String mapConnectivityToNetworkClass(List<ConnectivityResult> results) {
    if (results.contains(ConnectivityResult.wifi) ||
        results.contains(ConnectivityResult.ethernet)) {
      return 'wifi';
    }
    if (results.contains(ConnectivityResult.mobile)) {
      return 'cellular';
    }
    if (results.contains(ConnectivityResult.vpn) ||
        results.contains(ConnectivityResult.bluetooth) ||
        results.contains(ConnectivityResult.other)) {
      return 'other';
    }
    return 'unknown';
  }

  static String classifySendFailureStage(
    Object error, {
    required String activeStage,
  }) {
    if (error is AuthException) return 'auth';
    if (ErrorResolver.isNetworkError(error)) return 'network';
    if (error is PostgrestException) {
      if (error.code == '42501') return 'permission';
      return activeStage == 'insert' ? 'insert' : 'unknown';
    }
    if (activeStage == 'encrypt') return 'encrypt';
    if (activeStage == 'upload') return 'upload';
    if (activeStage == 'insert') return 'insert';
    return 'unknown';
  }

  static String normalizeVideoCodec(String? mimeType) {
    if (mimeType == null || mimeType.trim().isEmpty) return 'none';
    final raw = mimeType.trim().toLowerCase();
    final name = raw.contains('/') ? raw.split('/').last : raw;
    switch (name) {
      case 'vp8':
        return 'vp8';
      case 'vp9':
        return 'vp9';
      case 'h264':
        return 'h264';
      case 'av1':
      case 'av01':
        return 'av1';
      default:
        return 'other';
    }
  }

  static String normalizeAudioCodec(String? mimeType) {
    if (mimeType == null || mimeType.trim().isEmpty) return 'none';
    final raw = mimeType.trim().toLowerCase();
    final name = raw.contains('/') ? raw.split('/').last : raw;
    if (name == 'opus') return 'opus';
    return 'other';
  }

  static String mapTurnFetchOutcome(String? outcome) {
    switch (outcome?.trim().toLowerCase()) {
      case 'cache':
        return 'ok_cache';
      case 'fresh':
        return 'ok_network';
      case 'fallback':
        return 'fallback';
      case 'failed':
        return 'failed';
      default:
        return 'not_used';
    }
  }

  Future<DiagnosticDeviceTier> resolveDeviceTier() async {
    if (_cachedTier != null) return _cachedTier!;
    var appVersion = '0.0.0';
    var platform = 'other';
    var osBucket = 'unknown';
    var ramBucket = 'unknown';
    var cpuBucket = 'unknown';

    try {
      final info = await PackageInfo.fromPlatform();
      if (info.version.isNotEmpty) appVersion = info.version;
    } catch (_) {}

    try {
      cpuBucket = DiagnosticDeviceTier.bucketCpuCores(Platform.numberOfProcessors);
      final deviceInfo = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        platform = 'android';
        final android = await deviceInfo.androidInfo;
        osBucket = DiagnosticDeviceTier.bucketAndroidSdk(android.version.sdkInt);
        try {
          final ramBytes =
              await _securityChannel.invokeMethod<int>('getTotalRamBytes');
          ramBucket = DiagnosticDeviceTier.bucketRamBytes(ramBytes);
        } catch (_) {}
      } else if (Platform.isIOS) {
        platform = 'ios';
        final ios = await deviceInfo.iosInfo;
        final major = int.tryParse(ios.systemVersion.split('.').first);
        osBucket = DiagnosticDeviceTier.bucketIosMajor(major);
      }
    } catch (_) {}

    _cachedTier = DiagnosticDeviceTier(
      appVersion: appVersion,
      platform: platform,
      osBucket: osBucket,
      ramBucket: ramBucket,
      cpuCoresBucket: cpuBucket,
    );
    return _cachedTier!;
  }

  Future<bool> submitCallDiagnostic({
    required String callKind,
    required bool connected,
    String networkClass = 'unknown',
    String failureStage = 'none',
    int durationSeconds = 0,
    String videoCodec = 'none',
    String audioCodec = 'none',
    String selectedCandidateType = 'unknown',
    String selectedProtocol = 'unknown',
    String turnFetchResult = 'not_used',
    int endLadderLevel = 0,
    int ladderTransitions = 0,
    int iceRestartCount = 0,
    bool dataSaverEnabled = false,
    int receiverQualityRequests = 0,
    int freezeCount = 0,
    int avgRttMs = 0,
    int lossPctX10 = 0,
    int avgJitterMs = 0,
    String qualityLimitationReason = 'none',
  }) async {
    if (!canCollect) return false;
    final tier = await resolveDeviceTier();
    final payload = DiagnosticsPayloadBuilder.buildCallPayload(
      tier: tier,
      callKind: callKind,
      connected: connected,
      networkClass: networkClass,
      failureStage: failureStage,
      durationBucket: DiagnosticDeviceTier.bucketDurationSec(durationSeconds),
      videoCodec: videoCodec,
      audioCodec: audioCodec,
      selectedCandidateType: selectedCandidateType,
      selectedProtocol: selectedProtocol,
      turnFetchResult: turnFetchResult,
      endLadderLevel: endLadderLevel,
      ladderTransitions: ladderTransitions,
      iceRestartCount: iceRestartCount,
      dataSaverEnabled: dataSaverEnabled,
      receiverQualityRequests: receiverQualityRequests,
      freezeCount: freezeCount,
      avgRttMs: avgRttMs,
      lossPctX10: lossPctX10,
      avgJitterMs: avgJitterMs,
      qualityLimitationReason: qualityLimitationReason,
    );
    return _invokeRpc('submit_call_diagnostic', payload);
  }

  Future<bool> flushChatDiagnostics() async {
    if (!canCollect || !chatCollector.hasActivity) return false;
    final rawCounters = chatCollector.takeRawCountersAndReset();
    if (rawCounters == null) return false;
    final tier = await resolveDeviceTier();
    final payload = DiagnosticsPayloadBuilder.buildChatPayload(
      tier: tier,
      counters: rawCounters,
    );
    return _invokeRpc('submit_chat_diagnostic', payload);
  }

  static const Set<String> allowedBootstrapCodes = <String>{
    'OK',
    'KEYSTORE_MISSING',
    'KEYSTORE_CORRUPT',
    'KEYSTORE_ERROR',
    'RUST_INIT',
    'REDB_LOCKED',
    'REDB_ERROR',
    'PUBLISH_RPC',
    'TIMEOUT',
    'NETWORK',
    'SESSION_NOT_ELIGIBLE',
    'UNKNOWN',
  };

  static const int _maxRecentBootstrapOutcomes = 50;
  final List<Map<String, Object>> _recentBootstrapOutcomes = <Map<String, Object>>[];

  @visibleForTesting
  void Function(Map<String, Object> outcome)? onBootstrapOutcomeForTest;

  /// Salinan read-only log ring buffer bootstrap v2 (hanya kode whitelist).
  List<Map<String, Object>> get recentBootstrapOutcomes =>
      List<Map<String, Object>>.unmodifiable(_recentBootstrapOutcomes);

  /// Membersihkan ring buffer bootstrap (dipanggil saat opt-out / reset uji).
  void clearBootstrapOutcomes() {
    _recentBootstrapOutcomes.clear();
  }

  /// Mencatat hasil bootstrap Protokol v2 menggunakan kode whitelist tertutup
  /// tanpa path, uid, atau teks error mentah (Adendum 6 / R1).
  /// Tidak mengirim key asing ke RPC `submit_chat_diagnostic` agar tetap
  /// mematuhi allowlist migrasi 193.
  Future<bool> recordBootstrapOutcome({
    required String code,
    required String phase,
    required bool success,
    required int latencyMs,
  }) async {
    if (!canCollect) return false;
    final safeCode = allowedBootstrapCodes.contains(code) ? code : 'UNKNOWN';
    final safePhase = const {'local', 'network', 'retry', 'session'}.contains(phase)
        ? phase
        : 'session';
    final bucketMs = latencyMs < 0 ? 0 : (latencyMs > 60000 ? 60000 : latencyMs);
    final outcome = <String, Object>{
      'event': 'v2_bootstrap',
      'code': safeCode,
      'phase': safePhase,
      'success': success,
      'latency_ms_bucket': (bucketMs ~/ 100) * 100,
    };
    if (_recentBootstrapOutcomes.length >= _maxRecentBootstrapOutcomes) {
      _recentBootstrapOutcomes.removeAt(0);
    }
    _recentBootstrapOutcomes.add(outcome);
    onBootstrapOutcomeForTest?.call(Map<String, Object>.unmodifiable(outcome));
    debugPrint(
      '[OptInDiag][v2_bootstrap] code=$safeCode phase=$safePhase ok=$success bucketMs=${outcome['latency_ms_bucket']}',
    );
    return true;
  }

  Future<bool> _invokeRpc(String rpcName, Map<String, dynamic> payload) async {
    try {
      if (rpcOverride != null) {
        await rpcOverride!(rpcName, payload);
        return true;
      }
      await Supabase.instance.client.rpc(rpcName, params: {'p_payload': payload});
      return true;
    } catch (_) {
      // Kegagalan kirim dibuang (Keputusan 5A), tidak mengganggu panggilan/chat.
      return false;
    }
  }
}
