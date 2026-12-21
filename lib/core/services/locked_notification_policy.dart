/// Jenis event notifikasi yang dievaluasi oleh [LockedNotificationPolicy].
enum LockedNotificationKind {
  message,
  call,
  sos,
  trip,
  securityAlert,
  deviceCommand,
  unknown,
}

/// Keputusan kebijakan notifikasi (fail-closed).
enum LockedNotificationAction {
  suppressSilent,
  showGeneric,
  deliverFull,
}

/// Kebijakan tunggal terpusat untuk evaluasi notifikasi saat aplikasi terkunci,
/// mode sesi (master/decoy/duress), panggilan aktif, dan status vault.
class LockedNotificationPolicy {
  const LockedNotificationPolicy._();

  static LockedNotificationKind kindFromTypeString(String? raw) {
    switch (raw) {
      case 'message':
        return LockedNotificationKind.message;
      case 'call':
        return LockedNotificationKind.call;
      case 'sos':
      case 'sos_ended':
        return LockedNotificationKind.sos;
      case 'trip_confirm':
      case 'trip_delayed':
        return LockedNotificationKind.trip;
      case 'security_alert':
        return LockedNotificationKind.securityAlert;
      case 'device_command':
        return LockedNotificationKind.deviceCommand;
      default:
        return LockedNotificationKind.unknown;
    }
  }

  static String normalizeSessionMode(String? raw) {
    switch (raw) {
      case 'duress':
        return 'duress';
      case 'decoy':
        return 'decoy';
      default:
        return 'master';
    }
  }

  static LockedNotificationAction evaluate({
    required bool? isLocked,
    required bool? lockedNotificationsEnabled,
    required LockedNotificationKind kind,
    bool isActiveCall = false,
    bool isVaultRestricted = false,
    bool isRoomMuted = false,
    String sessionMode = 'master',
  }) {
    if (kind == LockedNotificationKind.deviceCommand ||
        kind == LockedNotificationKind.unknown) {
      return LockedNotificationAction.suppressSilent;
    }

    final mode = normalizeSessionMode(sessionMode);
    if (mode == 'duress') {
      return LockedNotificationAction.suppressSilent;
    }
    // Keputusan terkunci 3: "Senyapkan" membungkam pesan & panggilan masuk
    // (terbuka/terkunci, kedua sesi PIN, mengalahkan saklar global). SOS tetap lolos.
    if (isRoomMuted &&
        (kind == LockedNotificationKind.message ||
            kind == LockedNotificationKind.call)) {
      return LockedNotificationAction.suppressSilent;
    }

    // Fail-closed: keadaan kunci tidak diketahui = terkunci; saklar tidak terbaca = Nonaktif.
    final effectiveLocked = isLocked ?? true;
    final effectiveEnabled = lockedNotificationsEnabled ?? false;

    // Keputusan terkunci 21 Desember 2026:
    // Saat aplikasi terkunci, notifikasi SELALU generik penuh (judul & isi) tanpa
    // sidik jari sesi PIN — kontak vault tetap berbunyi generik bila saklar aktif,
    // baik sesudah PIN utama maupun PIN kedua. Penekanan vault hanya berlaku saat terbuka.
    if (effectiveLocked) {
      if (kind == LockedNotificationKind.sos ||
          kind == LockedNotificationKind.trip ||
          kind == LockedNotificationKind.securityAlert) {
        return LockedNotificationAction.showGeneric;
      }
      return effectiveEnabled
          ? LockedNotificationAction.showGeneric
          : LockedNotificationAction.suppressSilent;
    }

    if (mode == 'decoy' && isVaultRestricted) {
      return LockedNotificationAction.suppressSilent;
    }

    if (isActiveCall && kind == LockedNotificationKind.message) {
      return LockedNotificationAction.suppressSilent;
    }

    return LockedNotificationAction.deliverFull;
  }
}
