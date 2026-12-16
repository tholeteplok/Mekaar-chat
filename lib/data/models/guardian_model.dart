class Guardian {
  final String id;
  final String ownerId;
  final String guardianId;
  final String name; // Joined profile name / username
  final String email; // Joined profile email
  final String? avatarUrl; // Joined profile avatar URL
  final Map<String, bool> permissions;
  final String storageOption; // 'stream_only' | 'save_server' | 'save_drive' | 'save_drive_temp'
  final String status; // 'pending' | 'active' | 'expired'
  final DateTime? expiresAt;
  final DateTime createdAt;
  final DateTime updatedAt;

  Guardian({
    required this.id,
    required this.ownerId,
    required this.guardianId,
    required this.name,
    required this.email,
    this.avatarUrl,
    required this.permissions,
    required this.storageOption,
    required this.status,
    this.expiresAt,
    required this.createdAt,
    required this.updatedAt,
  });

  bool get isPermanent => expiresAt == null;

  int get daysRemaining {
    if (expiresAt == null) return 0;
    final diff = expiresAt!.toUtc().difference(DateTime.now().toUtc());
    if (diff.isNegative) return 0;
    return diff.inDays;
  }

  bool get isExpired {
    if (status == 'expired') return true;
    if (expiresAt == null) return false;
    return expiresAt!.toUtc().isBefore(DateTime.now().toUtc());
  }

  factory Guardian.fromJson(Map<String, dynamic> json) {
    // Permissions parsing
    final rawPerms = json['permissions'] as Map<String, dynamic>? ?? {};
    final perms = <String, bool>{
      'gps': rawPerms['gps'] as bool? ?? false,
      'mic': rawPerms['mic'] as bool? ?? false,
      'video': rawPerms['video'] as bool? ?? false,
    };

    // Extract name, email, and avatarUrl from profile join if present, otherwise fallback
    String guardianName = 'User';
    String guardianEmail = '';
    String? guardianAvatarUrl;

    String? nonEmptyTrimmed(dynamic raw) {
      if (raw is! String) return null;
      final t = raw.trim();
      return t.isEmpty ? null : t;
    }

    String resolveProfileName(Map<String, dynamic> profile) {
      return nonEmptyTrimmed(profile['display_name']) ??
          nonEmptyTrimmed(profile['full_name']) ??
          nonEmptyTrimmed(profile['username']) ??
          'User';
    }

    final joinedProfile =
        (json['profiles'] ?? json['guardian_profile']) as Map<String, dynamic>?;
    if (joinedProfile != null) {
      guardianName = resolveProfileName(joinedProfile);
      guardianEmail = joinedProfile['email'] as String? ?? '';
      guardianAvatarUrl = nonEmptyTrimmed(joinedProfile['avatar_url']);
    } else {
      guardianName = nonEmptyTrimmed(json['name']) ?? 'User';
      guardianEmail = json['email'] as String? ?? '';
      guardianAvatarUrl = nonEmptyTrimmed(json['avatar_url']);
    }

    return Guardian(
      id: json['id']?.toString() ?? '',
      ownerId: json['owner_id']?.toString() ?? '',
      guardianId: json['guardian_id']?.toString() ?? '',
      name: guardianName,
      email: guardianEmail,
      avatarUrl: guardianAvatarUrl,
      permissions: perms,
      storageOption: json['storage_option'] as String? ?? 'stream_only',
      status: json['status'] as String? ?? 'pending',
      expiresAt: json['expires_at'] != null
          ? DateTime.tryParse(json['expires_at'].toString())
          : null,
      createdAt: json['created_at'] != null
          ? (DateTime.tryParse(json['created_at'].toString()) ?? DateTime.now())
          : DateTime.now(),
      updatedAt: json['updated_at'] != null
          ? (DateTime.tryParse(json['updated_at'].toString()) ?? DateTime.now())
          : DateTime.now(),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'owner_id': ownerId,
      'guardian_id': guardianId,
      'permissions': permissions,
      'storage_option': storageOption,
      'status': status,
      'expires_at': expiresAt?.toIso8601String(),
      'created_at': createdAt.toIso8601String(),
      'updated_at': updatedAt.toIso8601String(),
    };
  }

  Guardian copyWith({
    String? id,
    String? ownerId,
    String? guardianId,
    String? name,
    String? email,
    String? avatarUrl,
    Map<String, bool>? permissions,
    String? storageOption,
    String? status,
    DateTime? expiresAt,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    return Guardian(
      id: id ?? this.id,
      ownerId: ownerId ?? this.ownerId,
      guardianId: guardianId ?? this.guardianId,
      name: name ?? this.name,
      email: email ?? this.email,
      avatarUrl: avatarUrl ?? this.avatarUrl,
      permissions: permissions ?? this.permissions,
      storageOption: storageOption ?? this.storageOption,
      status: status ?? this.status,
      expiresAt: expiresAt ?? this.expiresAt,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}
