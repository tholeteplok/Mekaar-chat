import '../../core/utils/profile_name_resolver.dart';

enum LastSeenPrivacy {
  everyone('everyone', 'Semua orang'),
  contacts('contacts', 'Kontak saya'),
  nobody('nobody', 'Tidak ada');

  final String value;
  final String label;
  const LastSeenPrivacy(this.value, this.label);

  static LastSeenPrivacy fromValue(String? value) {
    return LastSeenPrivacy.values.firstWhere(
      (e) => e.value == value,
      orElse: () => LastSeenPrivacy.everyone,
    );
  }
}

class Profile {
  final String id;
  final String username;
  final String email;
  final String pinHash;
  final DateTime? pinLockedUntil;
  final String? duressPinHash;
  final bool hasPin;
  final String? fullName;
  final String? displayName;
  final String? avatarUrl;
  final String? bio;
  final DateTime createdAt;
  final DateTime updatedAt;
  final LastSeenPrivacy lastSeenPrivacy;
  final LastSeenPrivacy avatarPrivacy;
  final LastSeenPrivacy bioPrivacy;
  final bool readReceiptsEnabled;
  final int autoDeleteDefaultHours;
  final bool twoFaEnabled;
  final String? twoFaSecret;
  final String? lastLoginDevice;
  final DateTime? lastLoginAt;
  final DateTime? lastSeenAt;
  final String? e2eePublicKey;
  final String? ed25519IdentityKey;
  final DateTime? e2eeKeyUpdatedAt;
  final String? fcmToken;
  final bool isSuspended;
  final DateTime? suspendedAt;
  final String? suspensionReason;
  final bool isAdmin;
  final bool legalHoldActive;
  final String? legalHoldCaseRef;
  final String chatInvitationMode;
  final String groupInvitationMode;
  final DateTime? usernameLastChangedAt;
  final String? lastSecurityEvent;

  Profile({
    required this.id,
    required this.username,
    required this.email,
    required this.pinHash,
    this.pinLockedUntil,
    this.duressPinHash,
    this.hasPin = false,
    this.fullName,
    this.displayName,
    this.avatarUrl,
    this.bio,
    required this.createdAt,
    required this.updatedAt,
    this.lastSeenPrivacy = LastSeenPrivacy.everyone,
    this.avatarPrivacy = LastSeenPrivacy.everyone,
    this.bioPrivacy = LastSeenPrivacy.everyone,
    this.readReceiptsEnabled = true,
    this.autoDeleteDefaultHours = 0,
    this.twoFaEnabled = false,
    this.twoFaSecret,
    this.lastLoginDevice,
    this.lastLoginAt,
    this.lastSeenAt,
    this.e2eePublicKey,
    this.ed25519IdentityKey,
    this.e2eeKeyUpdatedAt,
    this.fcmToken,
    this.isSuspended = false,
    this.suspendedAt,
    this.suspensionReason,
    this.isAdmin = false,
    this.legalHoldActive = false,
    this.legalHoldCaseRef,
    this.chatInvitationMode = 'approved_only',
    this.groupInvitationMode = 'approved_only',
    this.usernameLastChangedAt,
    this.lastSecurityEvent,
  });

  bool get hasUsername => username.trim().isNotEmpty;

  String get effectiveName => ProfileNameResolver.resolve(
        displayName: displayName,
        fullName: fullName,
        username: username,
        fallback: 'User',
      );

  String effectiveNameOr(String fallback) => ProfileNameResolver.resolve(
        displayName: displayName,
        fullName: fullName,
        username: username,
        fallback: fallback,
      );

  int get remainingUsernameCooldownDays {
    if (usernameLastChangedAt == null) return 0;
    final diff = DateTime.now().difference(usernameLastChangedAt!).inDays;
    const cooldownDays = 60;
    if (diff >= cooldownDays) return 0;
    final rem = cooldownDays - diff;
    return rem <= 0 ? 1 : rem;
  }

  bool get canChangeUsername => remainingUsernameCooldownDays == 0;

  factory Profile.fromJson(Map<String, dynamic> json) {
    return Profile(
      id: json['id'] as String,
      username: json['username'] as String? ?? '',
      email: json['email'] as String? ?? '',
      pinHash: json['pin_hash'] as String? ?? '',
      pinLockedUntil: json['pin_locked_until'] != null
          ? DateTime.parse(json['pin_locked_until'] as String)
          : null,
      duressPinHash: json['duress_pin_hash'] as String?,
      hasPin: json['has_pin'] as bool? ?? false,
      fullName: json['full_name'] as String?,
      displayName: json['display_name'] as String?,
      avatarUrl: json['avatar_url'] as String?,
      bio: json['bio'] as String?,
      createdAt: json['created_at'] != null ? DateTime.parse(json['created_at'] as String) : DateTime.now(),
      updatedAt: json['updated_at'] != null ? DateTime.parse(json['updated_at'] as String) : DateTime.now(),
      lastSeenPrivacy:
          LastSeenPrivacy.fromValue(json['last_seen_privacy'] as String?),
      avatarPrivacy:
          LastSeenPrivacy.fromValue(json['avatar_privacy'] as String?),
      bioPrivacy: LastSeenPrivacy.fromValue(json['bio_privacy'] as String?),
      readReceiptsEnabled: json['read_receipts_enabled'] as bool? ?? true,
      autoDeleteDefaultHours: json['auto_delete_default_hours'] as int? ?? 0,
      twoFaEnabled: json['two_fa_enabled'] as bool? ?? false,
      twoFaSecret: json['two_fa_secret'] as String?,
      lastLoginDevice: json['last_login_device'] as String?,
      lastLoginAt: json['last_login_at'] != null
          ? DateTime.parse(json['last_login_at'] as String)
          : null,
      lastSeenAt: json['last_seen_at'] != null
          ? DateTime.parse(json['last_seen_at'] as String)
          : null,
      e2eePublicKey: json['e2ee_public_key'] as String?,
      ed25519IdentityKey: json['ed25519_identity_key'] as String?,
      e2eeKeyUpdatedAt: json['e2ee_key_updated_at'] != null
          ? DateTime.tryParse(json['e2ee_key_updated_at'].toString())?.toUtc()
          : null,
      fcmToken: json['fcm_token'] as String?,
      isSuspended: json['is_suspended'] as bool? ?? false,
      suspendedAt: json['suspended_at'] != null
          ? DateTime.parse(json['suspended_at'] as String)
          : null,
      suspensionReason: json['suspension_reason'] as String?,
      isAdmin: json['is_admin'] as bool? ?? false,
      legalHoldActive: json['legal_hold_active'] as bool? ?? false,
      legalHoldCaseRef: json['legal_hold_case_ref'] as String?,
      chatInvitationMode: json['chat_invitation_mode'] as String? ?? 'approved_only',
      groupInvitationMode: json['group_invitation_mode'] as String? ?? 'approved_only',
      usernameLastChangedAt: json['username_last_changed_at'] != null
          ? DateTime.parse(json['username_last_changed_at'] as String)
          : null,
      lastSecurityEvent: json['last_security_event'] as String?,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'username': username,
      'email': email,
      'pin_hash': pinHash,
      'has_pin': hasPin,
      'pin_locked_until': pinLockedUntil?.toIso8601String(),
      'full_name': fullName,
      'display_name': displayName,
      'avatar_url': avatarUrl,
      'bio': bio,
      'created_at': createdAt.toIso8601String(),
      'updated_at': updatedAt.toIso8601String(),
      'last_seen_privacy': lastSeenPrivacy.value,
      'avatar_privacy': avatarPrivacy.value,
      'bio_privacy': bioPrivacy.value,
      'read_receipts_enabled': readReceiptsEnabled,
      'auto_delete_default_hours': autoDeleteDefaultHours,
      'two_fa_enabled': twoFaEnabled,
      'two_fa_secret': twoFaSecret,
      'last_login_device': lastLoginDevice,
      'last_login_at': lastLoginAt?.toIso8601String(),
      'last_seen_at': lastSeenAt?.toIso8601String(),
      'e2ee_public_key': e2eePublicKey,
      'ed25519_identity_key': ed25519IdentityKey,
      'e2ee_key_updated_at': e2eeKeyUpdatedAt?.toUtc().toIso8601String(),
      'fcm_token': fcmToken,
      'is_suspended': isSuspended,
      'suspended_at': suspendedAt?.toIso8601String(),
      'suspension_reason': suspensionReason,
      'is_admin': isAdmin,
      'legal_hold_active': legalHoldActive,
      'legal_hold_case_ref': legalHoldCaseRef,
      'chat_invitation_mode': chatInvitationMode,
      'group_invitation_mode': groupInvitationMode,
      'username_last_changed_at': usernameLastChangedAt?.toIso8601String(),
      'last_security_event': lastSecurityEvent,
    };
  }

  Profile copyWith({
    String? id,
    String? username,
    String? email,
    String? pinHash,
    DateTime? pinLockedUntil,
    bool? hasPin,
    String? fullName,
    String? displayName,
    String? avatarUrl,
    String? bio,
    DateTime? createdAt,
    DateTime? updatedAt,
    LastSeenPrivacy? lastSeenPrivacy,
    LastSeenPrivacy? avatarPrivacy,
    LastSeenPrivacy? bioPrivacy,
    bool? readReceiptsEnabled,
    int? autoDeleteDefaultHours,
    bool? twoFaEnabled,
    String? twoFaSecret,
    String? lastLoginDevice,
    DateTime? lastLoginAt,
    DateTime? lastSeenAt,
    String? e2eePublicKey,
    String? ed25519IdentityKey,
    DateTime? e2eeKeyUpdatedAt,
    String? fcmToken,
    bool? isSuspended,
    DateTime? suspendedAt,
    String? suspensionReason,
    bool? isAdmin,
    bool? legalHoldActive,
    String? legalHoldCaseRef,
    String? chatInvitationMode,
    String? groupInvitationMode,
    DateTime? usernameLastChangedAt,
    String? lastSecurityEvent,
  }) {
    return Profile(
      id: id ?? this.id,
      username: username ?? this.username,
      email: email ?? this.email,
      pinHash: pinHash ?? this.pinHash,
      pinLockedUntil: pinLockedUntil ?? this.pinLockedUntil,
      hasPin: hasPin ?? this.hasPin,
      fullName: fullName ?? this.fullName,
      displayName: displayName ?? this.displayName,
      avatarUrl: avatarUrl ?? this.avatarUrl,
      bio: bio ?? this.bio,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      lastSeenPrivacy: lastSeenPrivacy ?? this.lastSeenPrivacy,
      avatarPrivacy: avatarPrivacy ?? this.avatarPrivacy,
      bioPrivacy: bioPrivacy ?? this.bioPrivacy,
      readReceiptsEnabled: readReceiptsEnabled ?? this.readReceiptsEnabled,
      autoDeleteDefaultHours:
          autoDeleteDefaultHours ?? this.autoDeleteDefaultHours,
      twoFaEnabled: twoFaEnabled ?? this.twoFaEnabled,
      twoFaSecret: twoFaSecret ?? this.twoFaSecret,
      lastLoginDevice: lastLoginDevice ?? this.lastLoginDevice,
      lastLoginAt: lastLoginAt ?? this.lastLoginAt,
      lastSeenAt: lastSeenAt ?? this.lastSeenAt,
      e2eePublicKey: e2eePublicKey ?? this.e2eePublicKey,
      ed25519IdentityKey: ed25519IdentityKey ?? this.ed25519IdentityKey,
      e2eeKeyUpdatedAt: e2eeKeyUpdatedAt ?? this.e2eeKeyUpdatedAt,
      fcmToken: fcmToken ?? this.fcmToken,
      isSuspended: isSuspended ?? this.isSuspended,
      suspendedAt: suspendedAt ?? this.suspendedAt,
      suspensionReason: suspensionReason ?? this.suspensionReason,
      isAdmin: isAdmin ?? this.isAdmin,
      legalHoldActive: legalHoldActive ?? this.legalHoldActive,
      legalHoldCaseRef: legalHoldCaseRef ?? this.legalHoldCaseRef,
      chatInvitationMode: chatInvitationMode ?? this.chatInvitationMode,
      groupInvitationMode: groupInvitationMode ?? this.groupInvitationMode,
      usernameLastChangedAt:
          usernameLastChangedAt ?? this.usernameLastChangedAt,
      lastSecurityEvent: lastSecurityEvent ?? this.lastSecurityEvent,
    );
  }
}
