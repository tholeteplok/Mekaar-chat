class SOSSession {
  final String id;
  final String userId;
  final String? guardianId;
  final DateTime startedAt;
  final DateTime? endedAt;
  final DateTime? pressedAt;
  final DateTime? lastSeenAt;
  final String? clientRequestId;
  final String status; // 'active' | 'ended' | 'auto_ended'
  final bool gpsEnabled;
  final bool micEnabled;
  final bool videoEnabled;
  final String? endedReason; // 'manual' | 'timer' | 'inactivity' | 'auto_ended_idle' | 'auto_ended_max_duration' | 'cancelled_after_dispatch' | 'renew_signature'
  final String? message;
  final String? sosPublicKey;
  final DateTime createdAt;

  SOSSession({
    required this.id,
    required this.userId,
    this.guardianId,
    required this.startedAt,
    this.endedAt,
    this.pressedAt,
    this.lastSeenAt,
    this.clientRequestId,
    required this.status,
    this.gpsEnabled = true,
    this.micEnabled = false,
    this.videoEnabled = false,
    this.endedReason,
    this.message,
    this.sosPublicKey,
    required this.createdAt,
  });

  factory SOSSession.fromJson(Map<String, dynamic> json) {
    return SOSSession(
      id: json['id'] as String,
      userId: json['user_id'] as String,
      guardianId: json['guardian_id'] as String?,
      startedAt: DateTime.parse(json['started_at'] as String),
      endedAt: json['ended_at'] != null
          ? DateTime.parse(json['ended_at'] as String)
          : null,
      pressedAt: json['pressed_at'] != null
          ? DateTime.tryParse(json['pressed_at'] as String)
          : null,
      lastSeenAt: json['last_seen_at'] != null
          ? DateTime.tryParse(json['last_seen_at'] as String)
          : null,
      clientRequestId: json['client_request_id'] as String?,
      status: json['status'] as String? ?? 'active',
      gpsEnabled: json['gps_enabled'] as bool? ?? true,
      micEnabled: json['mic_enabled'] as bool? ?? false,
      videoEnabled: json['video_enabled'] as bool? ?? false,
      endedReason: json['ended_reason'] as String?,
      message: json['message'] as String?,
      sosPublicKey: json['sos_public_key'] as String?,
      createdAt: DateTime.parse(json['created_at'] as String),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'user_id': userId,
      'guardian_id': guardianId,
      'started_at': startedAt.toIso8601String(),
      'ended_at': endedAt?.toIso8601String(),
      if (pressedAt != null) 'pressed_at': pressedAt!.toIso8601String(),
      if (lastSeenAt != null) 'last_seen_at': lastSeenAt!.toIso8601String(),
      if (clientRequestId != null) 'client_request_id': clientRequestId,
      'status': status,
      'gps_enabled': gpsEnabled,
      'mic_enabled': micEnabled,
      'video_enabled': videoEnabled,
      'ended_reason': endedReason,
      'message': message,
      if (sosPublicKey != null) 'sos_public_key': sosPublicKey,
      'created_at': createdAt.toIso8601String(),
    };
  }

  SOSSession copyWith({
    String? id,
    String? userId,
    String? guardianId,
    DateTime? startedAt,
    DateTime? endedAt,
    DateTime? pressedAt,
    DateTime? lastSeenAt,
    String? clientRequestId,
    String? status,
    bool? gpsEnabled,
    bool? micEnabled,
    bool? videoEnabled,
    String? endedReason,
    String? message,
    String? sosPublicKey,
    DateTime? createdAt,
  }) {
    return SOSSession(
      id: id ?? this.id,
      userId: userId ?? this.userId,
      guardianId: guardianId ?? this.guardianId,
      startedAt: startedAt ?? this.startedAt,
      endedAt: endedAt ?? this.endedAt,
      pressedAt: pressedAt ?? this.pressedAt,
      lastSeenAt: lastSeenAt ?? this.lastSeenAt,
      clientRequestId: clientRequestId ?? this.clientRequestId,
      status: status ?? this.status,
      gpsEnabled: gpsEnabled ?? this.gpsEnabled,
      micEnabled: micEnabled ?? this.micEnabled,
      videoEnabled: videoEnabled ?? this.videoEnabled,
      endedReason: endedReason ?? this.endedReason,
      message: message ?? this.message,
      sosPublicKey: sosPublicKey ?? this.sosPublicKey,
      createdAt: createdAt ?? this.createdAt,
    );
  }
}
