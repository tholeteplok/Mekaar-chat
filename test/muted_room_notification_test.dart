import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/services/locked_notification_policy.dart';
import 'package:mekaar_chat/data/services/push_notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Senyapkan membungkam pesan dan panggilan', () {
    test('senyap_membungkam_pesan_dan_panggilan_saat_terkunci', () {
      const kinds = [
        ('pesan', LockedNotificationKind.message),
        ('panggilan', LockedNotificationKind.call),
        ('tak_terjawab', LockedNotificationKind.call),
      ];
      const lockStates = [true, false];
      const sessionModes = ['master', 'decoy'];
      const globalSwitches = [true, false];
      const vaultStates = [false, true];

      for (final (label, kind) in kinds) {
        for (final isLocked in lockStates) {
          for (final sessionMode in sessionModes) {
            for (final globalEnabled in globalSwitches) {
              for (final isVault in vaultStates) {
                // 1. Ruang disenyapkan: selalu senyap di seluruh matriks
                final mutedAction = LockedNotificationPolicy.evaluate(
                  isLocked: isLocked,
                  lockedNotificationsEnabled: globalEnabled,
                  kind: kind,
                  isVaultRestricted: isVault,
                  isRoomMuted: true,
                  sessionMode: sessionMode,
                );
                expect(
                  mutedAction,
                  LockedNotificationAction.suppressSilent,
                  reason:
                      'Muted $label harus senyap (locked=$isLocked, mode=$sessionMode, global=$globalEnabled, vault=$isVault)',
                );

                // 2. Ruang tidak disenyapkan: perilaku lama persis
                final unmutedAction = LockedNotificationPolicy.evaluate(
                  isLocked: isLocked,
                  lockedNotificationsEnabled: globalEnabled,
                  kind: kind,
                  isVaultRestricted: isVault,
                  isRoomMuted: false,
                  sessionMode: sessionMode,
                );
                // Keputusan terkunci 21 Desember 2026: saat terkunci, PIN utama & kedua identik
                // (evaluasi saklar global mendahului penekanan vault sesi decoy).
                final expectedUnmuted = isLocked
                    ? (globalEnabled
                          ? LockedNotificationAction.showGeneric
                          : LockedNotificationAction.suppressSilent)
                    : (sessionMode == 'decoy' && isVault)
                    ? LockedNotificationAction.suppressSilent
                    : LockedNotificationAction.deliverFull;
                expect(
                  unmutedAction,
                  expectedUnmuted,
                  reason:
                      'Unmuted $label harus sesuai kebijakan 21 Des 2026 (locked=$isLocked, mode=$sessionMode, global=$globalEnabled, vault=$isVault)',
                );
              }
            }
          }
        }
      }

      // 3. SOS pada ruang disenyapkan tetap berbunyi generik (saat terkunci) / penuh (saat terbuka)
      for (final isLocked in lockStates) {
        for (final sessionMode in sessionModes) {
          for (final globalEnabled in globalSwitches) {
            final sosAction = LockedNotificationPolicy.evaluate(
              isLocked: isLocked,
              lockedNotificationsEnabled: globalEnabled,
              kind: LockedNotificationKind.sos,
              isVaultRestricted: false,
              isRoomMuted: true,
              sessionMode: sessionMode,
            );
            expect(
              sosAction,
              isLocked
                  ? LockedNotificationAction.showGeneric
                  : LockedNotificationAction.deliverFull,
              reason:
                  'SOS pada ruang disenyapkan tetap aktif (locked=$isLocked, mode=$sessionMode, global=$globalEnabled)',
            );
          }
        }
      }
    });

    test('PushNotificationService.isRoomMuted menangani senyap permanen, berjangka, dan kedaluwarsa', () async {
      final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      SharedPreferences.setMockInitialValues({
        'mekaar_notif_muted_rooms_v1': jsonEncode({
          'room_perm': 0,
          'room_active': nowMs + 60000,
          'room_expired': nowMs - 1000,
        }),
      });

      expect(await PushNotificationService.isRoomMuted('room_perm'), isTrue);
      expect(await PushNotificationService.isRoomMuted('room_active'), isTrue);
      expect(await PushNotificationService.isRoomMuted('room_expired'), isFalse);
      expect(await PushNotificationService.isRoomMuted('room_normal'), isFalse);
    });
  });
}
