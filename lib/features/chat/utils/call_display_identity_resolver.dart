/// Permukaan UI/notifikasi yang menampilkan identitas lawan panggilan.
enum CallDisplaySurface {
  incoming,
  ongoing,
  missed,
  inCall,
}

/// Hasil resolusi identitas tampilan panggilan fail-closed (Bagian 7 Brief Gelombang 4).
class ResolvedCallDisplayIdentity {
  final String displayName;
  final String? avatarUrl;
  final String? avatarInitial;
  final bool isMasked;
  final bool canFetchAvatar;
  final bool shouldBlockGuestVaultCall;

  const ResolvedCallDisplayIdentity({
    required this.displayName,
    required this.avatarUrl,
    required this.avatarInitial,
    required this.isMasked,
    required this.canFetchAvatar,
    required this.shouldBlockGuestVaultCall,
  });
}

/// Satu sumber kebenaran fail-closed untuk identitas tampilan panggilan di seluruh
/// permukaan (incoming, panggilan penuh, mini/PiP, placeholder, chip muted, inisial,
/// semantik, notifikasi incoming/ongoing/missed, callback, dan diagnostik).
class CallDisplayIdentityResolver {
  CallDisplayIdentityResolver._();

  static const String genericIncomingTitle = 'Panggilan Masuk';
  static const String genericCallTitle = 'Mekaar';

  static ResolvedCallDisplayIdentity resolve({
    required CallDisplaySurface surface,
    required String? rawDisplayName,
    String? rawAvatarUrl,
    required bool isGuestOrDecoy,
    required bool isAppLocked,
    required bool isVaultStatusKnown,
    required bool isRoomOrPeerVaulted,
    required bool isVaultUnlockedForMaster,
  }) {
    final mustMask = !isVaultStatusKnown ||
        isAppLocked ||
        (isRoomOrPeerVaulted && (isGuestOrDecoy || !isVaultUnlockedForMaster));

    if (mustMask) {
      return ResolvedCallDisplayIdentity(
        displayName: surface == CallDisplaySurface.incoming
            ? genericIncomingTitle
            : genericCallTitle,
        avatarUrl: null,
        avatarInitial: null,
        isMasked: true,
        canFetchAvatar: false,
        shouldBlockGuestVaultCall: isGuestOrDecoy &&
            (!isVaultStatusKnown || isRoomOrPeerVaulted),
      );
    }

    final cleanName = rawDisplayName?.trim() ?? '';
    final effectiveName = cleanName.isNotEmpty
        ? cleanName
        : (surface == CallDisplaySurface.incoming
            ? genericIncomingTitle
            : genericCallTitle);
    final initial =
        cleanName.isNotEmpty ? cleanName.substring(0, 1).toUpperCase() : null;
    final cleanAvatar = rawAvatarUrl?.trim();

    return ResolvedCallDisplayIdentity(
      displayName: effectiveName,
      avatarUrl:
          (cleanAvatar != null && cleanAvatar.isNotEmpty) ? cleanAvatar : null,
      avatarInitial: initial,
      isMasked: false,
      canFetchAvatar: true,
      shouldBlockGuestVaultCall: false,
    );
  }
}
