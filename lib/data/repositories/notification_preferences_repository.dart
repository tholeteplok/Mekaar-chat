import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import '../../core/services/haptic_service.dart';
import '../models/notification_preferences.dart';
import '../services/push_notification_service.dart';
import '../services/supabase_service.dart';

class NotificationPreferencesRepository {
  final String? userIdOverride;

  const NotificationPreferencesRepository({this.userIdOverride});

  String? _resolveUid() {
    if (userIdOverride != null && userIdOverride!.isNotEmpty) {
      return userIdOverride;
    }
    try {
      if (SupabaseService.isInitialized) {
        final uid = SupabaseService().currentUserId;
        if (uid != null && uid.isNotEmpty) return uid;
      }
    } catch (_) {}
    return null;
  }

  Future<NotificationPreferences> load() async {
    final preferences = await SharedPreferences.getInstance();
    await _migrateLegacyPreferences(preferences);

    final haptics =
        preferences.getBool(NotificationPreferences.hapticsEnabledKey) ?? true;
    HapticService.updateEnabled(haptics);

    // Abaikan dan hapus kunci global lama (tidak dimigrasi karena pemilik tidak terbukti).
    if (preferences.containsKey(
      NotificationPreferences.lockedNotificationsEnabledKey,
    )) {
      await preferences.remove(
        NotificationPreferences.lockedNotificationsEnabledKey,
      );
    }

    final uid = _resolveUid();
    final bool lockedEnabled = (uid != null && uid.isNotEmpty)
        ? (preferences.getBool(
              '${NotificationPreferences.lockedNotificationsEnabledKey}_$uid',
            ) ??
            true)
        : true;
    await PushNotificationService.syncLockedNotificationsEnabled(
      lockedEnabled,
      ownerUserId: uid,
    );

    return NotificationPreferences(
      messageSound: _validatedPath(
        preferences.getString(NotificationPreferences.messageSoundKey),
        NotificationPreferences.defaultMessageSound,
      ),
      groupMessageSound: _validatedPath(
        preferences.getString(NotificationPreferences.groupMessageSoundKey),
        NotificationPreferences.defaultMessageSound,
      ),
      callSound: _validatedPath(
        preferences.getString(NotificationPreferences.callSoundKey),
        NotificationPreferences.defaultCallSound,
      ),
      sosSound: _validatedPath(
        preferences.getString(NotificationPreferences.sosSoundKey),
        NotificationPreferences.defaultSosSound,
      ),
      messageSoundEnabled:
          preferences.getBool(NotificationPreferences.messageSoundEnabledKey) ??
          true,
      groupNotificationsEnabled:
          preferences.getBool(
            NotificationPreferences.groupNotificationsEnabledKey,
          ) ??
          true,
      callSoundEnabled:
          preferences.getBool(NotificationPreferences.callSoundEnabledKey) ??
          true,
      hapticsEnabled: haptics,
      lockedNotificationsEnabled: lockedEnabled,
    );
  }

  Future<void> save(NotificationPreferences value) async {
    final preferences = await SharedPreferences.getInstance();
    await Future.wait([
      preferences.setString(
        NotificationPreferences.messageSoundKey,
        value.messageSound,
      ),
      preferences.setString(
        NotificationPreferences.groupMessageSoundKey,
        value.groupMessageSound,
      ),
      preferences.setString(
        NotificationPreferences.callSoundKey,
        value.callSound,
      ),
      preferences.setString(
        NotificationPreferences.sosSoundKey,
        value.sosSound,
      ),
      preferences.setBool(
        NotificationPreferences.messageSoundEnabledKey,
        value.messageSoundEnabled,
      ),
      preferences.setBool(
        NotificationPreferences.groupNotificationsEnabledKey,
        value.groupNotificationsEnabled,
      ),
      preferences.setBool(
        NotificationPreferences.callSoundEnabledKey,
        value.callSoundEnabled,
      ),
      preferences.setBool(
        NotificationPreferences.hapticsEnabledKey,
        value.hapticsEnabled,
      ),
    ]);
    final uid = _resolveUid();
    if (preferences.containsKey(
      NotificationPreferences.lockedNotificationsEnabledKey,
    )) {
      await preferences.remove(
        NotificationPreferences.lockedNotificationsEnabledKey,
      );
    }
    if (uid != null && uid.isNotEmpty) {
      await preferences.setBool(
        '${NotificationPreferences.lockedNotificationsEnabledKey}_$uid',
        value.lockedNotificationsEnabled,
      );
    }
    HapticService.updateEnabled(value.hapticsEnabled);
    await PushNotificationService.syncLockedNotificationsEnabled(
      value.lockedNotificationsEnabled,
      ownerUserId: uid,
    );
  }

  Future<void> _migrateLegacyPreferences(SharedPreferences preferences) async {
    if (preferences.containsKey(NotificationPreferences.messageSoundKey)) {
      return;
    }

    final legacy = preferences.getString(
      NotificationPreferences.legacyNormalSoundKey,
    );
    if (legacy != null && legacy.isNotEmpty) {
      await preferences.setString(
        NotificationPreferences.messageSoundKey,
        legacy,
      );
    }
  }

  String _validatedPath(String? path, String fallback) {
    if (path == null || path.isEmpty) return fallback;

    // Migrasi otomatis preferensi lama berbasis asset suara pesan yang sudah dihapus
    if (path == 'sounds/normal_chime.mp3' || path == 'sounds/msg_confirmation.wav') {
      return fallback == NotificationPreferences.defaultCallSound
          ? NotificationPreferences.defaultCallSound
          : NotificationPreferences.defaultMessageSound;
    }
    if (path == 'sounds/normal_playful.mp3' || path == 'sounds/msg_pop.wav') {
      return fallback == NotificationPreferences.defaultCallSound
          ? NotificationPreferences.defaultCallSound
          : NotificationPreferences.defaultMessageSound;
    }
    if (path == 'sounds/call_ringtone.wav') {
      return NotificationPreferences.defaultCallSound;
    }
    if (path == 'sounds/sos_siren.mp3' || path == 'sounds/sos_alarm.wav') {
      return NotificationPreferences.defaultSosSound;
    }
    if (path == 'sounds/sos_klaxon.mp3' || path == 'sounds/sos_scifi.wav') {
      return NotificationPreferences.alternateSosSound;
    }

    if (path.startsWith('sounds/')) return path;
    return File(path).existsSync() ? path : fallback;
  }
}
