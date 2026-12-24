/// Model undangan grup pending yang diterima oleh `auth.uid()`.
class GroupInvitation {
  final String id;
  final String roomId;
  final String groupName;
  final String? groupAvatarUrl;
  final String inviterId;
  final String inviterName;
  final String inviterUsername;
  final String? inviterAvatarUrl;
  final DateTime createdAt;
  final DateTime expiresAt;

  const GroupInvitation({
    required this.id,
    required this.roomId,
    required this.groupName,
    this.groupAvatarUrl,
    required this.inviterId,
    required this.inviterName,
    required this.inviterUsername,
    this.inviterAvatarUrl,
    required this.createdAt,
    required this.expiresAt,
  });

  bool isExpiredAt(DateTime nowUtc) => !expiresAt.toUtc().isAfter(nowUtc.toUtc());

  factory GroupInvitation.fromJson(Map<String, dynamic> json) {
    final createdRaw = json['created_at'] as String?;
    final expiresRaw = json['expires_at'] as String?;
    final createdAt = createdRaw != null
        ? DateTime.parse(createdRaw).toUtc()
        : DateTime.now().toUtc();
    final expiresAt = expiresRaw != null
        ? DateTime.parse(expiresRaw).toUtc()
        : createdAt.add(const Duration(days: 7));
    return GroupInvitation(
      id: json['id'] as String,
      roomId: json['room_id'] as String,
      groupName: (json['group_name'] as String?)?.trim().isNotEmpty == true
          ? (json['group_name'] as String).trim()
          : 'Grup',
      groupAvatarUrl: json['group_avatar_url'] as String?,
      inviterId: (json['inviter_id'] as String?) ?? '',
      inviterName: (json['inviter_name'] as String?)?.trim().isNotEmpty == true
          ? (json['inviter_name'] as String).trim()
          : 'Anggota',
      inviterUsername: (json['inviter_username'] as String?) ?? '',
      inviterAvatarUrl: json['inviter_avatar_url'] as String?,
      createdAt: createdAt,
      expiresAt: expiresAt,
    );
  }
}
